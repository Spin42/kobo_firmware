defmodule KoboFirmware.Checksum do
  @moduledoc """
  SHA-256 helpers for verifying file transfers between the host and the Kobo.

  Used by `mix kobo.install` to make every upload (and the partition backup)
  verifiable end-to-end: the host computes the local hash while reading the
  file, then re-asks the device to compute its own and compares.
  """

  alias KoboFirmware.SSH

  @chunk_bytes 64 * 1024

  @doc """
  Computes the SHA-256 of a local file by streaming it. Returns lowercase hex.
  """
  @spec local!(String.t()) :: String.t()
  def local!(path) do
    path
    |> File.stream!([], @chunk_bytes)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @doc """
  Asks the device for the SHA-256 of `remote_path` via `sha256sum`.

  Returns lowercase hex. Raises if the output cannot be parsed.
  """
  @spec remote!(pid(), String.t()) :: String.t()
  def remote!(session, remote_path) do
    output = SSH.run!(session, "sha256sum '#{remote_path}'")
    parse_sha256_output!(output, remote_path)
  end

  @doc """
  Verifies that `remote_path` on the device matches `expected_hex`.

  Raises with both hashes on mismatch.
  """
  @spec verify_remote!(pid(), String.t(), String.t()) :: :ok
  def verify_remote!(session, remote_path, expected_hex) do
    actual = remote!(session, remote_path)

    if actual != String.downcase(expected_hex) do
      raise """
      sha256 mismatch for #{remote_path}
        expected: #{expected_hex}
        actual:   #{actual}
      """
    end

    :ok
  end

  @doc false
  # Public for testing. Busybox `sha256sum` prints `<64 hex>  <path>`; some
  # variants prefix the path with `*` for binary mode. Pull out the first run
  # of 64 hex characters.
  @spec parse_sha256_output!(String.t(), String.t()) :: String.t()
  def parse_sha256_output!(output, path) do
    case Regex.run(~r/\b([a-fA-F0-9]{64})\b/, output) do
      [_, hex] ->
        String.downcase(hex)

      nil ->
        raise "could not parse sha256sum output for #{path}: #{inspect(output)}"
    end
  end
end
