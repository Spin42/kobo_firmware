defmodule KoboFirmware.DeviceIdentity do
  @moduledoc """
  Verifies that the Kobo on the other end of an SSH session actually is the
  device the `--device` flag claims, before anything state-changing runs.

  Every stock Kobo ships `/bin/kobo_config.sh`, which reads the PCB id from
  the NTX hardware-config partition and prints the product codename — e.g.
  `spaColour` for the Clara Colour, `monza` for the Libra Colour. Comparing
  that against the manifest's `:product` field prevents running a device
  profile (partition layout, init path, kernel modules) against the wrong
  hardware.
  """

  alias KoboFirmware.SSH

  @no_config_marker "__no_kobo_config__"
  @product_command "/bin/kobo_config.sh 2>/dev/null || echo #{@no_config_marker}"

  @doc """
  Detects the product name of the connected device and compares it against
  `device.product`.

  Returns the detected product name on match. Raises with a descriptive
  message when the device reports a different product, or when it does not
  look like a stock Kobo at all.
  """
  @spec verify!(pid(), KoboFirmware.Manifest.device()) :: String.t()
  def verify!(session, device) do
    case detect_product!(session) do
      product when product == device.product ->
        product

      product ->
        raise """
        Device identity mismatch — refusing to continue.
          expected: #{device.product} (#{device.name}, codename #{device.codename})
          detected: #{product}

        The connected Kobo reports a different product than the --device
        profile you selected. Running the wrong profile could back up the
        wrong partition or replace the wrong init binary.

        If this device is genuinely supported under another codename, re-run
        with the matching --device. If it is a new device, it needs a manifest
        entry first — see KoboFirmware.Manifest.
        """
    end
  end

  @doc """
  Returns the product name reported by `/bin/kobo_config.sh` on the device.

  Raises if the script is missing or its output cannot be parsed.
  """
  @spec detect_product!(pid()) :: String.t()
  def detect_product!(session) do
    output = SSH.run!(session, @product_command)

    case parse_product(output) do
      {:ok, @no_config_marker} ->
        raise """
        Could not detect the device model: /bin/kobo_config.sh not found.

        This does not look like a stock Kobo. The pre-flight identity check
        requires the stock OS to be running.
        """

      {:ok, product} ->
        product

      :error ->
        raise "could not parse kobo_config.sh output: #{inspect(output)}"
    end
  end

  @doc false
  # kobo_config.sh runs dd internally, and over the interactive PTY dd's
  # stderr ("1+0 records in ...") is merged into stdout. The product name is
  # the last non-empty line. Public for testing.
  @spec parse_product(String.t()) :: {:ok, String.t()} | :error
  def parse_product(output) do
    output
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last()
    |> case do
      nil -> :error
      product -> {:ok, product}
    end
  end
end
