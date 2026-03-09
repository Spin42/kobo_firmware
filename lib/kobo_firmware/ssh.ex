defmodule KoboFirmware.SSH do
  @moduledoc """
  Interactive SSH session for communicating with a Kobo e-reader.

  The Kobo's dropbear SSH server only works with interactive pty sessions.
  Non-interactive `ssh host command` returns exit 0 but no output, and `scp`
  hangs completely. This module works around those limitations by maintaining
  a persistent interactive SSH session via an Erlang Port.

  Commands are wrapped with unique markers to delimit output and capture exit
  codes. File transfers use base64 encoding piped through the same session.

  ## Usage

      {:ok, session} = KoboFirmware.SSH.connect("192.168.0.72", password: "root")
      {:ok, output} = KoboFirmware.SSH.run(session, "uname -a")
      :ok = KoboFirmware.SSH.upload(session, "/tmp/local_file", "/remote/path")
      :ok = KoboFirmware.SSH.download(session, "/remote/path", "/tmp/local_file")
      :ok = KoboFirmware.SSH.close(session)
  """

  use GenServer

  require Logger

  @default_timeout 60_000
  @connect_timeout 15_000
  @prompt_pattern "# "

  @ssh_options [
    "-tt",
    "-o",
    "StrictHostKeyChecking=no",
    "-o",
    "UserKnownHostsFile=/dev/null",
    "-o",
    "LogLevel=ERROR",
    "-o",
    "ConnectTimeout=10"
  ]

  # 2 KiB raw => ~2.7 KiB base64. Must fit within the PTY line buffer
  # (~4096 bytes on Linux) including the printf shell command wrapper.
  @upload_chunk_bytes 2_048

  # Port for the ephemeral HTTP server used by stream_upload
  @upload_http_port 8889

  defstruct [:port, :host, buffer: ""]

  # -- Public API --

  @doc """
  Opens a persistent interactive SSH session to the given host.

  Returns `{:ok, pid}` on success, where `pid` is the GenServer managing
  the session.

  ## Options

    * `:password` - root password (uses `sshpass`)
    * `:timeout` - connection timeout in ms (default #{@connect_timeout})
  """
  @spec connect(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def connect(host, opts \\ []) do
    GenServer.start_link(__MODULE__, {host, opts})
  end

  @doc """
  Runs a command on the Kobo and returns the output.

  Returns `{:ok, output}` on exit code 0, or `{:error, {output, exit_code}}`
  otherwise.

  ## Options

    * `:timeout` - command timeout in ms (default #{@default_timeout})
  """
  @spec run(pid(), String.t(), keyword()) :: {:ok, String.t()} | {:error, {String.t(), integer()}}
  def run(session, command, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    GenServer.call(session, {:run, command}, timeout + 5_000)
  end

  @doc """
  Runs a command on the Kobo. Raises on failure.
  """
  @spec run!(pid(), String.t(), keyword()) :: String.t()
  def run!(session, command, opts \\ []) do
    case run(session, command, opts) do
      {:ok, output} ->
        output

      {:error, {output, code}} ->
        raise "SSH command failed (exit #{code}):\n  Command: #{command}\n  Output: #{output}"
    end
  end

  @doc """
  Uploads a local file to the Kobo via base64 encoding over the interactive
  session.

  Handles files of any size by chunking the base64 data.
  """
  @spec upload(pid(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def upload(session, local_path, remote_path, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 300_000)
    GenServer.call(session, {:upload, local_path, remote_path}, timeout + 5_000)
  end

  @doc """
  Uploads a local file to the Kobo. Raises on failure.
  """
  @spec upload!(pid(), String.t(), String.t(), keyword()) :: :ok
  def upload!(session, local_path, remote_path, opts \\ []) do
    case upload(session, local_path, remote_path, opts) do
      :ok -> :ok
      {:error, reason} -> raise "Upload failed: #{inspect(reason)}"
    end
  end

  @doc """
  Downloads a file from the Kobo via base64 encoding over the interactive
  session.
  """
  @spec download(pid(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def download(session, remote_path, local_path, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 300_000)
    GenServer.call(session, {:download, remote_path, local_path}, timeout + 5_000)
  end

  @doc """
  Downloads a file from the Kobo. Raises on failure.
  """
  @spec download!(pid(), String.t(), String.t(), keyword()) :: :ok
  def download!(session, remote_path, local_path, opts \\ []) do
    case download(session, remote_path, local_path, opts) do
      :ok -> :ok
      {:error, reason} -> raise "Download failed: #{inspect(reason)}"
    end
  end

  @doc """
  Downloads a directory recursively from the Kobo.

  Uses `tar` on the remote side to pack the directory, streams it through
  base64, then unpacks on the host.
  """
  @spec download_recursive(pid(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def download_recursive(session, remote_path, local_path, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 300_000)
    GenServer.call(session, {:download_recursive, remote_path, local_path}, timeout + 5_000)
  end

  @doc """
  Downloads a directory recursively from the Kobo. Raises on failure.
  """
  @spec download_recursive!(pid(), String.t(), String.t(), keyword()) :: :ok
  def download_recursive!(session, remote_path, local_path, opts \\ []) do
    case download_recursive(session, remote_path, local_path, opts) do
      :ok -> :ok
      {:error, reason} -> raise "Recursive download failed: #{inspect(reason)}"
    end
  end

  @doc """
  Streams a block device (or large file) from the Kobo to a local file.

  Uses a three-step approach for speed:

    1. `dd` the device to a temp file on onboard storage (fast local I/O)
    2. Serve it via `busybox httpd` on the Kobo
    3. Download via HTTP to the host (full network speed, no base64 overhead)

  Cleans up the temp file and httpd process when done (or on error).

  ## Options

    * `:timeout` - total timeout in ms (default 1_800_000 = 30 min)
    * `:dd_timeout` - timeout for the `dd` step in ms (default 600_000)
    * `:on_progress` - `fun(bytes_so_far, total_bytes) -> :ok` called during HTTP download
  """
  @spec stream_download(pid(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def stream_download(session, remote_path, local_path, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 1_800_000)
    on_progress = Keyword.get(opts, :on_progress)

    File.mkdir_p!(Path.dirname(local_path))

    # Phase 1: dd + httpd (runs in GenServer)
    case GenServer.call(session, {:stream_download_prepare, remote_path, opts}, timeout + 5_000) do
      {:ok, url, total_bytes} ->
        # Phase 2: HTTP download (runs in caller's process)
        result = http_download(url, local_path, total_bytes, on_progress)

        # Phase 3: cleanup (runs in GenServer)
        GenServer.call(session, :stream_download_cleanup, 30_000)

        result

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Streams a block device from the Kobo to a local file. Raises on failure.
  """
  @spec stream_download!(pid(), String.t(), String.t(), keyword()) :: :ok
  def stream_download!(session, remote_path, local_path, opts \\ []) do
    case stream_download(session, remote_path, local_path, opts) do
      :ok -> :ok
      {:error, reason} -> raise "Stream download failed: #{inspect(reason)}"
    end
  end

  @doc """
  Uploads a large local file to the Kobo via HTTP.

  Starts an ephemeral HTTP server on the host, tells the Kobo to `wget`
  the file, then shuts down the server. Much faster than base64 encoding
  over the PTY for large files.

  ## Options

    * `:timeout` - total timeout in ms (default 1_800_000 = 30 min)
    * `:on_progress` - `fun(bytes_so_far, total_bytes) -> :ok` called periodically
  """
  @spec stream_upload(pid(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def stream_upload(session, local_path, remote_path, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 1_800_000)
    on_progress = Keyword.get(opts, :on_progress)

    unless File.exists?(local_path) do
      raise "Local file not found: #{local_path}"
    end

    file_size = File.stat!(local_path).size

    if on_progress, do: on_progress.(0, file_size)

    # Ensure remote directory exists
    remote_dir = path_dirname(remote_path)
    run!(session, "mkdir -p '#{remote_dir}'")

    # Determine the host IP as seen from the Kobo
    {:ok, host_ip} = resolve_host_ip(session)

    # Start the HTTP server on the host
    {:ok, server} = start_file_server(local_path, @upload_http_port)

    try do
      url = "http://#{host_ip}:#{@upload_http_port}/firmware"

      # Tell the Kobo to wget the file
      case run(session, "wget -q -O '#{remote_path}' '#{url}'", timeout: timeout) do
        {:ok, _output} ->
          if on_progress, do: on_progress.(file_size, file_size)

          # Verify size
          case run(session, "stat -c %s '#{remote_path}'") do
            {:ok, size_str} ->
              remote_size = size_str |> String.trim() |> String.to_integer()

              if remote_size == file_size do
                :ok
              else
                {:error, "Size mismatch: local=#{file_size} remote=#{remote_size}"}
              end

            {:error, reason} ->
              {:error, "Could not verify upload: #{inspect(reason)}"}
          end

        {:error, {output, code}} ->
          {:error, "wget failed (exit #{code}): #{output}"}
      end
    after
      stop_file_server(server)
    end
  end

  @doc """
  Uploads a large file to the Kobo via HTTP. Raises on failure.
  """
  @spec stream_upload!(pid(), String.t(), String.t(), keyword()) :: :ok
  def stream_upload!(session, local_path, remote_path, opts \\ []) do
    case stream_upload(session, local_path, remote_path, opts) do
      :ok -> :ok
      {:error, reason} -> raise "Stream upload failed: #{inspect(reason)}"
    end
  end

  @doc """
  Tests connectivity by running a simple echo command.
  """
  @spec test_connection(pid()) :: :ok | {:error, term()}
  def test_connection(session) do
    case run(session, "echo ok") do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Tests connectivity. Raises on failure.
  """
  @spec test_connection!(pid()) :: :ok
  def test_connection!(session) do
    case test_connection(session) do
      :ok -> :ok
      {:error, reason} -> raise "Connection test failed: #{inspect(reason)}"
    end
  end

  @doc """
  Closes the SSH session.
  """
  @spec close(pid()) :: :ok
  def close(session) do
    GenServer.stop(session, :normal)
  end

  # -- GenServer callbacks --

  @impl true
  def init({host, opts}) do
    password = Keyword.get(opts, :password)
    timeout = Keyword.get(opts, :timeout, @connect_timeout)

    {bin, args} = build_ssh_command(host, password)

    executable =
      System.find_executable(bin) ||
        raise "#{bin} not found in PATH. " <>
                if(bin == "sshpass", do: "Install sshpass for password auth.", else: "")

    port =
      Port.open(
        {:spawn_executable, executable},
        [:binary, :exit_status, :stderr_to_stdout, {:args, args}]
      )

    state = %__MODULE__{port: port, host: host, buffer: ""}

    # Wait for the initial shell prompt
    case wait_for_prompt(state, timeout) do
      {:ok, state} ->
        # Disable echo so our commands don't appear in the output
        send_raw(state, "stty -echo\n")
        state = drain_until_prompt(state, timeout)
        # Set a simple prompt we can reliably match
        send_raw(state, "PS1='# '\n")
        state = drain_until_prompt(state, timeout)
        {:ok, state}

      {:error, reason} ->
        Port.close(port)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:run, command}, _from, state) do
    marker = make_marker()
    start_marker = "===START_#{marker}==="
    end_marker = "===END_#{marker}_"

    # Wrap the command with markers. The end marker includes the exit code.
    wrapped =
      "echo '#{start_marker}'; (#{command}); echo '#{end_marker}'$?'==='\n"

    send_raw(state, wrapped)

    case collect_marked_output(state, start_marker, end_marker, @default_timeout) do
      {:ok, output, exit_code, new_state} ->
        if exit_code == 0 do
          {:reply, {:ok, output}, new_state}
        else
          {:reply, {:error, {output, exit_code}}, new_state}
        end

      {:error, reason, new_state} ->
        {:reply, {:error, {reason, -1}}, new_state}
    end
  end

  def handle_call({:upload, local_path, remote_path}, _from, state) do
    result = do_upload(state, local_path, remote_path)

    case result do
      {:ok, new_state} -> {:reply, :ok, new_state}
      {:error, reason, new_state} -> {:reply, {:error, reason}, new_state}
    end
  end

  def handle_call({:download, remote_path, local_path}, _from, state) do
    result = do_download(state, remote_path, local_path)

    case result do
      {:ok, new_state} -> {:reply, :ok, new_state}
      {:error, reason, new_state} -> {:reply, {:error, reason}, new_state}
    end
  end

  def handle_call({:download_recursive, remote_path, local_path}, _from, state) do
    result = do_download_recursive(state, remote_path, local_path)

    case result do
      {:ok, new_state} -> {:reply, :ok, new_state}
      {:error, reason, new_state} -> {:reply, {:error, reason}, new_state}
    end
  end

  def handle_call({:stream_download_prepare, remote_path, opts}, _from, state) do
    result = do_stream_download_prepare(state, remote_path, opts)

    case result do
      {:ok, url, total_bytes, new_state} ->
        {:reply, {:ok, url, total_bytes}, new_state}

      {:error, reason, new_state} ->
        {:reply, {:error, reason}, new_state}
    end
  end

  def handle_call(:stream_download_cleanup, _from, state) do
    state = do_stream_download_cleanup(state)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    {:noreply, %{state | buffer: state.buffer <> data}}
  end

  def handle_info({port, {:exit_status, _code}}, %{port: port} = state) do
    {:stop, :ssh_exited, state}
  end

  @impl true
  def terminate(_reason, %{port: port}) do
    send_port(port, "exit\n")

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      2_000 ->
        # Force close if exit doesn't work
        try do
          Port.close(port)
        rescue
          _ -> :ok
        end
    end

    :ok
  end

  # -- Private: SSH command building --

  defp build_ssh_command(host, nil) do
    {"ssh", @ssh_options ++ ["root@#{host}"]}
  end

  defp build_ssh_command(host, password) do
    {"sshpass", ["-p", password, "ssh"] ++ @ssh_options ++ ["root@#{host}"]}
  end

  # -- Private: prompt handling --

  defp wait_for_prompt(state, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for_prompt(state, deadline)
  end

  defp do_wait_for_prompt(state, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :connect_timeout}
    else
      receive do
        {port, {:data, data}} when port == state.port ->
          new_buffer = state.buffer <> data
          new_state = %{state | buffer: new_buffer}

          if prompt_in_buffer?(new_buffer) do
            {:ok, %{new_state | buffer: ""}}
          else
            do_wait_for_prompt(new_state, deadline)
          end

        {port, {:exit_status, code}} when port == state.port ->
          {:error, {:ssh_exited, code}}
      after
        min(remaining, 100) ->
          do_wait_for_prompt(state, deadline)
      end
    end
  end

  defp drain_until_prompt(state, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_drain_until_prompt(state, deadline)
  end

  defp do_drain_until_prompt(state, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      %{state | buffer: ""}
    else
      receive do
        {port, {:data, data}} when port == state.port ->
          new_buffer = state.buffer <> data

          if prompt_in_buffer?(new_buffer) do
            %{state | buffer: ""}
          else
            do_drain_until_prompt(%{state | buffer: new_buffer}, deadline)
          end
      after
        min(remaining, 100) ->
          if prompt_in_buffer?(state.buffer) do
            %{state | buffer: ""}
          else
            do_drain_until_prompt(state, deadline)
          end
      end
    end
  end

  defp prompt_in_buffer?(buffer) do
    # Match a shell prompt at the end of the buffer (after a newline or at start)
    String.ends_with?(buffer, @prompt_pattern) or
      String.contains?(buffer, "\n" <> @prompt_pattern)
  end

  # -- Private: marker-based command execution --

  defp collect_marked_output(state, start_marker, end_marker_prefix, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_collect_marked(state, start_marker, end_marker_prefix, deadline)
  end

  defp do_collect_marked(state, start_marker, end_marker_prefix, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, "timeout waiting for command output", state}
    else
      # Check if the buffer already contains a complete response
      case extract_marked_response(state.buffer, start_marker, end_marker_prefix) do
        {:ok, output, exit_code, rest} ->
          # Drain any remaining prompt characters
          new_state = %{state | buffer: rest}
          {:ok, String.trim(output), exit_code, new_state}

        :incomplete ->
          receive do
            {port, {:data, data}} when port == state.port ->
              new_state = %{state | buffer: state.buffer <> data}
              do_collect_marked(new_state, start_marker, end_marker_prefix, deadline)

            {port, {:exit_status, _code}} when port == state.port ->
              {:error, "SSH session closed unexpectedly", state}
          after
            min(remaining, 100) ->
              do_collect_marked(state, start_marker, end_marker_prefix, deadline)
          end
      end
    end
  end

  defp extract_marked_response(buffer, start_marker, end_marker_prefix) do
    # Pattern: ...===START_<marker>===\n<output>===END_<marker>_<exit_code>===\n...
    with start_pos when start_pos != nil <- :binary.match(buffer, start_marker),
         {start_byte, start_len} <- start_pos,
         output_start <- start_byte + start_len,
         # Skip the newline after start marker
         output_start <- skip_newline(buffer, output_start),
         end_pos when end_pos != nil <- find_end_marker(buffer, end_marker_prefix, output_start) do
      {end_byte, exit_code, after_end} = end_pos
      output = binary_part(buffer, output_start, end_byte - output_start)
      rest = binary_part(buffer, after_end, byte_size(buffer) - after_end)
      {:ok, output, exit_code, rest}
    else
      _ -> :incomplete
    end
  end

  defp skip_newline(buffer, pos) do
    if pos < byte_size(buffer) and :binary.at(buffer, pos) == ?\n do
      pos + 1
    else
      pos
    end
  end

  defp find_end_marker(buffer, prefix, search_from) do
    search_area = binary_part(buffer, search_from, byte_size(buffer) - search_from)

    case :binary.match(search_area, prefix) do
      {offset, _len} ->
        abs_pos = search_from + offset
        # Find the closing ===
        rest =
          binary_part(
            buffer,
            abs_pos + byte_size(prefix),
            byte_size(buffer) - abs_pos - byte_size(prefix)
          )

        case :binary.match(rest, "===") do
          {code_len, 3} ->
            code_str = binary_part(rest, 0, code_len)

            case Integer.parse(code_str) do
              {exit_code, ""} ->
                # +3 for the closing ===, then skip any trailing newline
                after_end = abs_pos + byte_size(prefix) + code_len + 3
                after_end = skip_newline(buffer, after_end)
                {abs_pos, exit_code, after_end}

              _ ->
                nil
            end

          _ ->
            nil
        end

      :nomatch ->
        nil
    end
  end

  # -- Private: file operations --

  defp do_upload(state, local_path, remote_path) do
    unless File.exists?(local_path) do
      {:error, "Local file not found: #{local_path}", state}
    else
      # Ensure the remote directory exists
      remote_dir = path_dirname(remote_path)

      marker = make_marker()
      start_marker = "===START_#{marker}==="
      end_marker = "===END_#{marker}_"

      # Create the remote directory
      send_raw(state, "mkdir -p '#{remote_dir}'\n")
      state = drain_until_prompt(state, @default_timeout)

      # Upload in chunks using base64
      # Strategy: write base64 chunks to a temp file, then decode in one go
      file_size = File.stat!(local_path).size
      temp_remote = "/tmp/kobo_upload_#{marker}"

      # Clear the temp file
      send_raw(state, "> '#{temp_remote}'\n")
      state = drain_until_prompt(state, @default_timeout)

      # Stream base64 data in chunks
      # Each chunk gets a trailing newline so busybox base64 -d can parse it
      state =
        File.stream!(local_path, @upload_chunk_bytes)
        |> Enum.reduce(state, fn chunk, acc_state ->
          b64 = Base.encode64(chunk)
          send_raw(acc_state, "printf '%s\\n' '#{b64}' >> '#{temp_remote}'\n")
          drain_until_prompt(acc_state, @default_timeout)
        end)

      # Decode the base64 temp file to the final destination
      send_raw(
        state,
        "echo '#{start_marker}'; base64 -d '#{temp_remote}' > '#{remote_path}' 2>&1; echo '#{end_marker}'$?'==='\n"
      )

      case collect_marked_output(state, start_marker, end_marker, @default_timeout) do
        {:ok, _output, 0, new_state} ->
          # Clean up temp file
          send_raw(new_state, "rm -f '#{temp_remote}'\n")
          new_state = drain_until_prompt(new_state, @default_timeout)

          # Verify size
          verify_marker = make_marker()
          v_start = "===START_#{verify_marker}==="
          v_end = "===END_#{verify_marker}_"

          send_raw(
            new_state,
            "echo '#{v_start}'; stat -c %s '#{remote_path}' 2>&1; echo '#{v_end}'$?'==='\n"
          )

          case collect_marked_output(new_state, v_start, v_end, @default_timeout) do
            {:ok, size_str, 0, final_state} ->
              remote_size = String.trim(size_str) |> String.to_integer()

              if remote_size == file_size do
                {:ok, final_state}
              else
                {:error, "Size mismatch: local=#{file_size} remote=#{remote_size}", final_state}
              end

            {:ok, err, _code, final_state} ->
              {:error, "Could not verify upload: #{err}", final_state}

            {:error, reason, final_state} ->
              {:error, reason, final_state}
          end

        {:ok, output, code, new_state} ->
          send_raw(new_state, "rm -f '#{temp_remote}'\n")
          new_state = drain_until_prompt(new_state, @default_timeout)
          {:error, "base64 decode failed (exit #{code}): #{output}", new_state}

        {:error, reason, new_state} ->
          {:error, reason, new_state}
      end
    end
  end

  defp do_download(state, remote_path, local_path) do
    File.mkdir_p!(Path.dirname(local_path))

    marker = make_marker()
    start_marker = "===START_#{marker}==="
    end_marker = "===END_#{marker}_"

    send_raw(
      state,
      "echo '#{start_marker}'; base64 '#{remote_path}' 2>&1; echo '#{end_marker}'$?'==='\n"
    )

    case collect_marked_output(state, start_marker, end_marker, 300_000) do
      {:ok, b64_output, 0, new_state} ->
        # Decode the base64 data and write to file
        clean_b64 = b64_output |> String.replace(~r/\s+/, "")

        case Base.decode64(clean_b64) do
          {:ok, data} ->
            File.write!(local_path, data)
            {:ok, new_state}

          :error ->
            {:error, "Failed to decode base64 response", new_state}
        end

      {:ok, output, code, new_state} ->
        {:error, "Remote base64 failed (exit #{code}): #{output}", new_state}

      {:error, reason, new_state} ->
        {:error, reason, new_state}
    end
  end

  defp do_download_recursive(state, remote_path, local_path) do
    File.mkdir_p!(local_path)

    marker = make_marker()
    start_marker = "===START_#{marker}==="
    end_marker = "===END_#{marker}_"

    # Use tar to pack the directory, pipe through base64
    send_raw(
      state,
      "echo '#{start_marker}'; tar -cf - -C '#{remote_path}' . 2>/dev/null | base64; echo '#{end_marker}'$?'==='\n"
    )

    case collect_marked_output(state, start_marker, end_marker, 300_000) do
      {:ok, b64_output, 0, new_state} ->
        clean_b64 = b64_output |> String.replace(~r/\s+/, "")

        case Base.decode64(clean_b64) do
          {:ok, tar_data} ->
            # Write tar data to a temp file and extract
            tmp_tar = Path.join(System.tmp_dir!(), "kobo_dl_#{marker}.tar")
            File.write!(tmp_tar, tar_data)

            case System.cmd("tar", ["-xf", tmp_tar, "-C", local_path], stderr_to_stdout: true) do
              {_, 0} ->
                File.rm(tmp_tar)
                {:ok, new_state}

              {output, code} ->
                File.rm(tmp_tar)
                {:error, "tar extract failed (exit #{code}): #{output}", new_state}
            end

          :error ->
            {:error, "Failed to decode base64 tar data", new_state}
        end

      {:ok, output, code, new_state} ->
        {:error, "Remote tar|base64 failed (exit #{code}): #{output}", new_state}

      {:error, reason, new_state} ->
        {:error, reason, new_state}
    end
  end

  @http_port 8888

  defp do_stream_download_prepare(state, remote_path, opts) do
    dd_timeout = Keyword.get(opts, :dd_timeout, 600_000)

    temp_name = "backup_#{make_marker()}.img"
    temp_remote = "/mnt/onboard/.nerves/#{temp_name}"

    # Step 1: dd to onboard storage
    dd_cmd = "dd if='#{remote_path}' of='#{temp_remote}' bs=1M"

    marker = make_marker()
    start_marker = "===START_#{marker}==="
    end_marker = "===END_#{marker}_"

    send_raw(
      state,
      "echo '#{start_marker}'; #{dd_cmd} 2>&1; echo '#{end_marker}'$?'==='\n"
    )

    case collect_marked_output(state, start_marker, end_marker, dd_timeout) do
      {:ok, _output, 0, state} ->
        # Get the file size for progress reporting
        sz_marker = make_marker()
        sz_start = "===START_#{sz_marker}==="
        sz_end = "===END_#{sz_marker}_"

        send_raw(
          state,
          "echo '#{sz_start}'; stat -c %s '#{temp_remote}'; echo '#{sz_end}'$?'==='\n"
        )

        {total_bytes, state} =
          case collect_marked_output(state, sz_start, sz_end, 10_000) do
            {:ok, output, 0, state} ->
              case Integer.parse(String.trim(output)) do
                {size, _} -> {size, state}
                :error -> {0, state}
              end

            {_, _, _, state} ->
              {0, state}
          end

        # Kill any leftover httpd, then start a fresh one
        kill_marker = make_marker()
        k_start = "===START_#{kill_marker}==="
        k_end = "===END_#{kill_marker}_"

        send_raw(
          state,
          "echo '#{k_start}'; killall httpd 2>/dev/null; sleep 1; echo '#{k_end}'$?'==='\n"
        )

        state =
          case collect_marked_output(state, k_start, k_end, 10_000) do
            {:ok, _, _, state} -> state
            {:error, _, state} -> state
          end

        httpd_marker = make_marker()
        h_start = "===START_#{httpd_marker}==="
        h_end = "===END_#{httpd_marker}_"

        # Start httpd as daemon (no -f), then wait for it to be ready
        send_raw(
          state,
          "echo '#{h_start}'; busybox httpd -p #{@http_port} -h /mnt/onboard/.nerves 2>&1 && sleep 1; echo '#{h_end}'$?'==='\n"
        )

        case collect_marked_output(state, h_start, h_end, 10_000) do
          {:ok, _output, 0, state} ->
            url = "http://#{state.host}:#{@http_port}/#{temp_name}"
            # Store temp_remote for cleanup
            state = Map.put(state, :stream_temp_remote, temp_remote)
            {:ok, url, total_bytes, state}

          {:ok, output, code, state} ->
            {:error, "httpd failed to start (exit #{code}): #{output}", state}

          {:error, reason, state} ->
            {:error, reason, state}
        end

      {:ok, output, code, state} ->
        {:error, "dd failed (exit #{code}): #{String.slice(output, 0, 200)}", state}

      {:error, reason, state} ->
        {:error, reason, state}
    end
  end

  defp do_stream_download_cleanup(state) do
    temp_remote = Map.get(state, :stream_temp_remote, "")

    cleanup_marker = make_marker()
    c_start = "===START_#{cleanup_marker}==="
    c_end = "===END_#{cleanup_marker}_"

    send_raw(
      state,
      "echo '#{c_start}'; kill $(pidof httpd) 2>/dev/null; rm -f '#{temp_remote}'; echo '#{c_end}'$?'==='\n"
    )

    state =
      case collect_marked_output(state, c_start, c_end, 10_000) do
        {:ok, _, _, state} -> state
        {:error, _, state} -> state
      end

    Map.delete(state, :stream_temp_remote)
  end

  # HTTP download — runs in the caller's process using curl
  defp http_download(url, local_path, total_bytes, on_progress) do
    curl = System.find_executable("curl") || System.find_executable("wget")

    unless curl do
      raise "Neither curl nor wget found in PATH"
    end

    if on_progress && total_bytes > 0 do
      on_progress.(0, total_bytes)
    end

    case System.cmd("curl", ["-sSL", "-o", local_path, url], stderr_to_stdout: true) do
      {_, 0} ->
        if on_progress && total_bytes > 0 do
          actual = File.stat!(local_path).size
          on_progress.(actual, total_bytes)
        end

        :ok

      {output, code} ->
        {:error, "curl failed (exit #{code}): #{output}"}
    end
  end

  # -- Private: helpers --

  defp send_raw(%{port: port}, data) do
    send_port(port, data)
  end

  defp send_port(port, data) do
    Port.command(port, data)
  end

  defp make_marker do
    :crypto.strong_rand_bytes(8) |> Base.hex_encode32(case: :lower, padding: false)
  end

  defp path_dirname(path) do
    case String.split(path, "/") |> Enum.drop(-1) |> Enum.join("/") do
      "" -> "/"
      dir -> dir
    end
  end

  # -- Private: HTTP file server for stream_upload --

  # Determine the host machine's IP address as seen from the Kobo.
  # Asks the Kobo for the SSH client IP from its environment.
  defp resolve_host_ip(session) do
    case run(session, "echo $SSH_CLIENT") do
      {:ok, output} ->
        case String.split(String.trim(output)) do
          [ip | _] -> {:ok, ip}
          _ -> {:error, "Could not parse SSH_CLIENT: #{output}"}
        end

      {:error, _} = err ->
        err
    end
  end

  # Start a minimal TCP server that serves a single file over HTTP.
  # Returns {:ok, %{listener: listen_socket, task: acceptor_task}}.
  defp start_file_server(local_path, port) do
    file_size = File.stat!(local_path).size

    {:ok, listen} =
      :gen_tcp.listen(port, [
        :binary,
        active: false,
        reuseaddr: true,
        packet: :http_bin,
        backlog: 5
      ])

    task =
      Task.async(fn ->
        serve_file_loop(listen, local_path, file_size)
      end)

    {:ok, %{listener: listen, task: task}}
  end

  defp stop_file_server(%{listener: listen, task: task}) do
    :gen_tcp.close(listen)
    Task.shutdown(task, 5_000)
    :ok
  end

  defp serve_file_loop(listen, local_path, file_size) do
    case :gen_tcp.accept(listen, 5_000) do
      {:ok, sock} ->
        serve_one_request(sock, local_path, file_size)
        :gen_tcp.close(sock)
        # Keep serving in case wget retries
        serve_file_loop(listen, local_path, file_size)

      {:error, :timeout} ->
        # Check if listen socket is still open
        serve_file_loop(listen, local_path, file_size)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        :ok
    end
  end

  defp serve_one_request(sock, local_path, file_size) do
    # Read and discard the HTTP request
    drain_http_request(sock)

    # Switch to raw mode for sending the response body
    :inet.setopts(sock, packet: :raw)

    header =
      "HTTP/1.0 200 OK\r\n" <>
        "Content-Type: application/octet-stream\r\n" <>
        "Content-Length: #{file_size}\r\n" <>
        "Connection: close\r\n" <>
        "\r\n"

    :gen_tcp.send(sock, header)

    # Stream the file in 64KB chunks
    File.stream!(local_path, 65_536)
    |> Enum.each(fn chunk ->
      :gen_tcp.send(sock, chunk)
    end)
  end

  defp drain_http_request(sock) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, :http_eoh} ->
        :ok

      {:ok, {:http_request, _method, _uri, _version}} ->
        drain_http_request(sock)

      {:ok, {:http_header, _, _field, _, _value}} ->
        drain_http_request(sock)

      {:ok, {:http_error, _}} ->
        drain_http_request(sock)

      {:error, _} ->
        :ok
    end
  end
end
