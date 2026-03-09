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

  Both tasks require a `--device` flag with the Kobo codename (e.g.
  `spa_colour` for the Kobo Clara Colour). See `KoboFirmware.Manifest`
  for built-in devices and how to override the manifest from your project
  config.

  ## Prerequisites

  - A Kobo e-reader with SSH access enabled (e.g. via KoboRoot.tgz hack)
  - The Kobo must be connected to the same network as the build machine
  - A Nerves project with a matching Nerves system for the device
  """
end
