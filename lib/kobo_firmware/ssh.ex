defmodule KoboFirmware.SSH do
  @moduledoc """
  SSH and SCP operations for communicating with a Kobo e-reader.

  Uses the system `ssh` and `scp` commands rather than Erlang's `:ssh`
  module, because Kobo's dropbear SSH server is more reliably compatible
  with the OpenSSH client.

  When a password is provided, `sshpass` is used to pipe it to ssh/scp.
  """

  @common_options [
    "-o",
    "StrictHostKeyChecking=no",
    "-o",
    "UserKnownHostsFile=/dev/null",
    "-o",
    "LogLevel=ERROR",
    "-o",
    "ConnectTimeout=10"
  ]

  @doc """
  Returns the common SSH options used by all commands.

  Useful when building custom SSH invocations (e.g. with `Port.open/2`).
  """
  @spec common_options() :: [String.t()]
  def common_options, do: @common_options

  @doc """
  Returns `{binary, args}` for an SSH command, suitable for use with
  `Port.open/2` or `System.cmd/3`.

  The returned args include common options but NOT the command to run —
  append `["root@host", command]` yourself.
  """
  @spec ssh_command_prefix(keyword()) :: {String.t(), [String.t()]}
  def ssh_command_prefix(opts \\ []) do
    password = Keyword.get(opts, :password)

    case password do
      nil -> {"ssh", @common_options}
      pass -> {"sshpass", ["-p", pass, "ssh"] ++ @common_options}
    end
  end

  @doc """
  Runs a command on the Kobo over SSH.

  ## Options

    * `:password` - root password for the Kobo (uses `sshpass`)
    * `:timeout` - command timeout in milliseconds (default 60_000)

  Returns `{:ok, output}` on success or `{:error, {output, exit_code}}`.
  """
  @spec run(String.t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def run(host, command, opts \\ []) do
    password = Keyword.get(opts, :password)
    timeout = Keyword.get(opts, :timeout, 60_000)

    {bin, args} = build_ssh_cmd(host, command, password)

    case System.cmd(bin, args, stderr_to_stdout: true, timeout: timeout) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, code} -> {:error, {String.trim(output), code}}
    end
  end

  @doc """
  Runs a command on the Kobo over SSH. Raises on failure.
  """
  @spec run!(String.t(), String.t(), keyword()) :: String.t()
  def run!(host, command, opts \\ []) do
    case run(host, command, opts) do
      {:ok, output} ->
        output

      {:error, {output, code}} ->
        Mix.raise(
          "SSH command failed (exit #{code}) on #{host}:\n" <>
            "  Command: #{command}\n  Output: #{output}"
        )
    end
  end

  @doc """
  Downloads a file from the Kobo via SCP.
  """
  @spec download!(String.t(), String.t(), String.t(), keyword()) :: :ok
  def download!(host, remote_path, local_path, opts \\ []) do
    password = Keyword.get(opts, :password)
    timeout = Keyword.get(opts, :timeout, 300_000)

    File.mkdir_p!(Path.dirname(local_path))

    {bin, args} = build_scp_cmd(host, remote_path, local_path, :download, password, false)

    case System.cmd(bin, args, stderr_to_stdout: true, timeout: timeout) do
      {_output, 0} ->
        :ok

      {output, code} ->
        Mix.raise(
          "SCP download failed (exit #{code}):\n" <>
            "  Remote: #{host}:#{remote_path}\n  Local: #{local_path}\n  Output: #{String.trim(output)}"
        )
    end
  end

  @doc """
  Uploads a file to the Kobo via SCP.
  """
  @spec upload!(String.t(), String.t(), String.t(), keyword()) :: :ok
  def upload!(host, local_path, remote_path, opts \\ []) do
    password = Keyword.get(opts, :password)
    timeout = Keyword.get(opts, :timeout, 300_000)

    {bin, args} = build_scp_cmd(host, local_path, remote_path, :upload, password, false)

    case System.cmd(bin, args, stderr_to_stdout: true, timeout: timeout) do
      {_output, 0} ->
        :ok

      {output, code} ->
        Mix.raise(
          "SCP upload failed (exit #{code}):\n" <>
            "  Local: #{local_path}\n  Remote: #{host}:#{remote_path}\n  Output: #{String.trim(output)}"
        )
    end
  end

  @doc """
  Downloads a directory recursively from the Kobo via SCP.
  """
  @spec download_recursive!(String.t(), String.t(), String.t(), keyword()) :: :ok
  def download_recursive!(host, remote_path, local_path, opts \\ []) do
    password = Keyword.get(opts, :password)
    timeout = Keyword.get(opts, :timeout, 300_000)

    File.mkdir_p!(local_path)

    {bin, args} = build_scp_cmd(host, remote_path, local_path, :download, password, true)

    case System.cmd(bin, args, stderr_to_stdout: true, timeout: timeout) do
      {_output, 0} ->
        :ok

      {output, code} ->
        Mix.raise(
          "SCP recursive download failed (exit #{code}):\n" <>
            "  Remote: #{host}:#{remote_path}\n  Local: #{local_path}\n  Output: #{String.trim(output)}"
        )
    end
  end

  @doc """
  Tests SSH connectivity to the Kobo.
  """
  @spec test_connection!(String.t(), keyword()) :: :ok
  def test_connection!(host, opts \\ []) do
    case run(host, "echo ok", opts) do
      {:ok, _} -> :ok
      {:error, {output, _code}} -> Mix.raise("Cannot connect to Kobo at #{host}: #{output}")
    end
  end

  # -- Private: command builders --

  defp build_ssh_cmd(host, command, nil) do
    {"ssh", @common_options ++ ["root@#{host}", command]}
  end

  defp build_ssh_cmd(host, command, password) do
    {"sshpass", ["-p", password, "ssh"] ++ @common_options ++ ["root@#{host}", command]}
  end

  defp build_scp_cmd(host, source, dest, direction, password, recursive?) do
    recurse = if recursive?, do: ["-r"], else: []

    scp_args =
      @common_options ++
        recurse ++
        case direction do
          :download -> ["root@#{host}:#{source}", dest]
          :upload -> [source, "root@#{host}:#{dest}"]
        end

    case password do
      nil -> {"scp", scp_args}
      pass -> {"sshpass", ["-p", pass, "scp"] ++ scp_args}
    end
  end
end
