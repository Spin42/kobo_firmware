defmodule KoboFirmware do
  @moduledoc """
  Prepares a Kobo e-reader to run Nerves firmware.

  This library provides two Mix tasks that automate the full workflow:

  - `mix kobo.setup` — One-time project setup: connects to a stock Kobo
    over SSH, extracts proprietary firmware blobs into `rootfs_overlay`,
    and builds the initial firmware image.

  - `mix kobo.install` — One-time device installation: backs up the Kobo's
    OS partition to the host machine, uploads the firmware image and kernel
    modules, and installs the `init-nerves` boot script.

  After setup and installation, use the standard Nerves workflow:
  `mix firmware` to build and `mix upload` to deploy.

  ## Prerequisites

  - A Kobo e-reader with SSH access enabled (e.g. via KoboRoot.tgz hack)
  - The Kobo must be connected to the same network as the build machine
  - A Nerves project targeting `nerves_system_kobo_clara_colour`
  """
end
