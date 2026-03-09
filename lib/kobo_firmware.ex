defmodule KoboFirmware do
  @moduledoc """
  Prepares a Kobo e-reader to run Nerves firmware.

  This library provides two Mix tasks that automate the full workflow:

  - `mix kobo.firmware` — Connects to a stock Kobo over SSH, extracts
    firmware blobs and binaries into the rootfs overlay, then builds the
    Nerves firmware image.

  - `mix kobo.upload` — Backs up the Kobo's OS partition to the host
    machine, uploads the firmware image and kernel modules, and installs
    the `init-nerves` boot script.

  ## Prerequisites

  - A Kobo e-reader with SSH access enabled (e.g. via KoboRoot.tgz hack)
  - The Kobo must be connected to the same network as the build machine
  - A Nerves project targeting `nerves_system_kobo_clara_colour`
  """
end
