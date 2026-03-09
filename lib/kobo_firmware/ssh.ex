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

  # 48 KiB raw => 64 KiB base64. Fits comfortably in a single line/pipe buffer.
  @upload_chunk_bytes 49_152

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

  Reads the device in 1 MB chunks using `dd` with `skip=`/`count=1`,
  base64-encoding each chunk separately. This avoids saturating the PTY
  buffer or running out of memory on either side.

  ## Options

    * `:timeout` - total timeout in ms (default 1_800_000 = 30 min)
    * `:chunk_timeout` - per-chunk timeout in ms (default 60_000)
    * `:on_progress` - `fun(bytes_so_far, total_bytes) -> :ok` called after each chunk
  """
  @spec stream_download(pid(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def stream_download(session, remote_path, local_path, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 1_800_000)
    GenServer.call(session, {:stream_download, remote_path, local_path, opts}, timeout + 5_000)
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

  def handle_call({:stream_download, remote_path, local_path, opts}, _from, state) do
    result = do_stream_download(state, remote_path, local_path, opts)

    case result do
      {:ok, new_state} -> {:reply, :ok, new_state}
      {:error, reason, new_state} -> {:reply, {:error, reason}, new_state}
    end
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
      state =
        File.stream!(local_path, @upload_chunk_bytes)
        |> Enum.reduce(state, fn chunk, acc_state ->
          b64 = Base.encode64(chunk)
          # Use printf to avoid echo interpretation issues, append to temp file
          send_raw(acc_state, "printf '%s' '#{b64}' >> '#{temp_remote}'\n")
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

  defp do_stream_download(state, remote_path, local_path, opts) do
    File.mkdir_p!(Path.dirname(local_path))

    chunk_timeout = Keyword.get(opts, :chunk_timeout, 60_000)
    on_progress = Keyword.get(opts, :on_progress)

    # Step 1: Get the total size of the device/file
    size_marker = make_marker()
    s_start = "===START_#{size_marker}==="
    s_end = "===END_#{size_marker}_"

    send_raw(
      state,
      "echo '#{s_start}'; blockdev --getsize64 '#{remote_path}' 2>/dev/null || stat -c %s '#{remote_path}' 2>/dev/null || echo UNKNOWN; echo '#{s_end}'$?'==='\n"
    )

    case collect_marked_output(state, s_start, s_end, chunk_timeout) do
      {:ok, output, 0, state} ->
        case Integer.parse(String.trim(output)) do
          {total_bytes, _} ->
            do_chunked_download(
              state,
              remote_path,
              local_path,
              total_bytes,
              chunk_timeout,
              on_progress
            )

          :error ->
            {:error, "Cannot determine size: #{output}", state}
        end

      {:ok, _, _, state} ->
        {:error, "Cannot determine device size", state}

      {:error, reason, state} ->
        {:error, reason, state}
    end
  end

  defp do_chunked_download(
         state,
         remote_path,
         local_path,
         total_bytes,
         chunk_timeout,
         on_progress
       ) do
    chunk_size = 1_048_576
    total_chunks = div(total_bytes + chunk_size - 1, chunk_size)

    # Truncate/create the output file
    File.write!(local_path, "")
    fd = File.open!(local_path, [:append, :raw])

    result =
      Enum.reduce_while(0..(total_chunks - 1), {:ok, state}, fn chunk_idx, {:ok, acc_state} ->
        marker = make_marker()
        start_marker = "===START_#{marker}==="
        end_marker = "===END_#{marker}_"

        send_raw(
          acc_state,
          "echo '#{start_marker}'; dd if='#{remote_path}' bs=#{chunk_size} skip=#{chunk_idx} count=1 2>/dev/null | base64; echo '#{end_marker}'$?'==='\n"
        )

        case collect_marked_output(acc_state, start_marker, end_marker, chunk_timeout) do
          {:ok, b64_output, 0, new_state} ->
            clean_b64 = String.replace(b64_output, ~r/\s+/, "")

            case Base.decode64(clean_b64) do
              {:ok, data} ->
                IO.binwrite(fd, data)
                bytes_so_far = min((chunk_idx + 1) * chunk_size, total_bytes)

                if on_progress, do: on_progress.(bytes_so_far, total_bytes)

                {:cont, {:ok, new_state}}

              :error ->
                {:halt, {:error, "Failed to decode base64 at chunk #{chunk_idx}", new_state}}
            end

          {:ok, output, code, new_state} ->
            {:halt,
             {:error,
              "dd failed at chunk #{chunk_idx} (exit #{code}): #{String.slice(output, 0, 200)}",
              new_state}}

          {:error, reason, new_state} ->
            {:halt, {:error, reason, new_state}}
        end
      end)

    File.close(fd)

    case result do
      {:ok, final_state} ->
        {:ok, final_state}

      {:error, reason, final_state} ->
        File.rm(local_path)
        {:error, reason, final_state}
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
end
