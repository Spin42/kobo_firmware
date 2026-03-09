defmodule KoboFirmware.Manifest do
  @moduledoc """
  Defines the files that must be extracted from the Kobo's stock OS partition
  and placed into the Nerves rootfs_overlay so they are baked into the firmware.

  These are the same files that `BlobCopy` copies at runtime, but here we
  copy them at build time over SSH so the firmware is self-contained.
  """

  @doc """
  Returns the list of files/directories to extract from the Kobo's root
  filesystem (partition /dev/mmcblk0p10).

  Each entry is a map with:
    * `:remote` - absolute path on the Kobo
    * `:overlay` - path relative to the rootfs_overlay directory
    * `:type` - `:file`, `:directory`, or `:glob`
  """
  @spec rootfs_entries() :: [map()]
  def rootfs_entries do
    eink_entries() ++ wifi_entries()
  end

  @doc """
  Files needed for the e-ink display subsystem (mdpd, nvram).
  """
  @spec eink_entries() :: [map()]
  def eink_entries do
    [
      %{remote: "/usr/bin/mdpd", overlay: "usr/bin/mdpd", type: :file},
      %{remote: "/sbin/nvram_daemon", overlay: "sbin/nvram_daemon", type: :file},
      %{remote: "/lib/libnvram.so", overlay: "lib/libnvram.so", type: :file},
      %{remote: "/lib/libnvram_custom.so", overlay: "lib/libnvram_custom.so", type: :file}
    ]
  end

  @doc """
  Files needed for WiFi (firmware blobs, WMT tools, config).
  """
  @spec wifi_entries() :: [map()]
  def wifi_entries do
    [
      %{remote: "/lib/firmware", overlay: "lib/firmware", type: :directory},
      %{remote: "/usr/bin/wmt_loader", overlay: "usr/bin/wmt_loader", type: :file},
      %{remote: "/usr/bin/wmt_launcher", overlay: "usr/bin/wmt_launcher", type: :file},
      %{remote: "/etc/Wireless", overlay: "etc/Wireless", type: :directory},
      # Glob entries: all wmt/WMT config files in /etc
      %{remote: "/etc/*wmt*", overlay: "etc", type: :glob},
      %{remote: "/etc/*WMT*", overlay: "etc", type: :glob}
    ]
  end
end
