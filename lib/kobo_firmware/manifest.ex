defmodule KoboFirmware.Manifest do
  @moduledoc """
  Device-specific configuration and blob manifests for Kobo e-readers.

  Each supported device is identified by a codename (e.g. `"spa_colour"` for
  the Kobo Clara Colour). The manifest defines which proprietary files to
  extract from the stock OS, plus hardware details like partition layout,
  kernel version, and subsystem-specific configuration for WiFi and e-ink.

  ## Built-in devices

  | Codename       | Model              | Kernel  |
  |----------------|--------------------|---------|
  | `spa_colour`   | Kobo Clara Colour  | 4.9.77  |

  ## Subsystem configuration

  Each device includes subsystem-specific configuration under the `:wifi`
  and `:eink` keys. These are used by `kobo_wifi` and `kobo_eink` at
  runtime so that device-specific paths and parameters are defined in one
  place.

  ## Usage from other libraries

  Libraries that depend on `kobo_firmware` can retrieve the active device
  configuration at runtime:

      # In your Nerves project config:
      config :kobo_firmware, codename: "spa_colour"

      # At runtime in kobo_wifi / kobo_eink:
      device = KoboFirmware.Manifest.device!()
      device.wifi.module_dir   #=> "/drivers/mt8113t-ntx/mt66xx"
      device.eink.mdpd_binary  #=> "/usr/bin/mdpd"

  ## Overriding via application config

  To override the built-in manifest for a device, or to add a new device
  entirely, set the `:device` key in your project's config:

      # config/config.exs
      config :kobo_firmware, :device, %{
        codename: "spa_colour",
        entries: [
          %{remote: "/usr/bin/mdpd", overlay: "usr/bin/mdpd", type: :file},
          # ... your custom entries
        ]
      }

  Any keys you provide are merged on top of the built-in defaults for that
  codename. If the codename isn't built-in, a full device map is required.
  """

  @type entry :: %{
          remote: String.t(),
          overlay: String.t(),
          type: :file | :directory | :glob
        }

  @type wifi_config :: %{
          module_dir: String.t(),
          firmware_dir: String.t(),
          system_firmware_dir: String.t(),
          wmt_loader_binary: String.t(),
          wmt_launcher_binary: String.t(),
          wmt_wifi_device: String.t(),
          interface_name: String.t()
        }

  @type eink_config :: %{
          init_bin_partition: String.t(),
          init_bin_mount: String.t(),
          mdpd_binary: String.t(),
          nvram_daemon_binary: String.t(),
          nvram_data_dir: String.t()
        }

  @type device :: %{
          codename: String.t(),
          name: String.t(),
          product: String.t(),
          kernel_version: String.t(),
          root_partition: String.t(),
          onboard_partition: String.t(),
          init_bin_partition: String.t(),
          touch_device: String.t(),
          init_path: String.t(),
          kernel_modules: [{String.t(), String.t()}],
          nerves_system: String.t(),
          entries: [entry()],
          wifi: wifi_config(),
          eink: eink_config()
        }

  @builtin_devices %{
    "spa_colour" => %{
      codename: "spa_colour",
      name: "Kobo Clara Colour",
      # Product name reported by /bin/kobo_config.sh on the stock OS,
      # used by the pre-flight device identity check.
      product: "spaColour",
      kernel_version: "4.9.77",
      root_partition: "/dev/mmcblk0p10",
      onboard_partition: "/dev/mmcblk0p12",
      init_bin_partition: "/dev/mmcblk0p8",
      touch_device: "/dev/input/event1",
      init_path: "/sbin/init",
      kernel_modules: [
        {"squashfs", "kernel/fs/squashfs/squashfs.ko"},
        {"f2fs", "kernel/fs/f2fs/f2fs.ko"}
      ],
      nerves_system: "nerves_system_kobo_clara_colour",
      wifi: %{
        module_dir: "/drivers/mt8113t-ntx/mt66xx",
        firmware_dir: "/lib/firmware",
        system_firmware_dir: "/system/etc/firmware",
        wmt_loader_binary: "/usr/bin/wmt_loader",
        wmt_launcher_binary: "/usr/bin/wmt_launcher",
        wmt_wifi_device: "/dev/wmtWifi",
        interface_name: "wlan0"
      },
      eink: %{
        init_bin_partition: "/dev/mmcblk0p8",
        init_bin_mount: "/data/init_bin",
        mdpd_binary: "/usr/bin/mdpd",
        nvram_daemon_binary: "/sbin/nvram_daemon",
        nvram_data_dir: "/data/nvram"
      },
      entries: [
        # E-ink display daemon and its direct dependency
        %{remote: "/usr/bin/mdpd", overlay: "usr/bin/mdpd", type: :file},
        %{remote: "/usr/lib/libmdpd.so", overlay: "usr/lib/libmdpd.so", type: :file},
        # MDP platform library and its dependencies (dlopen'd by libmdpd.so at runtime)
        %{remote: "/usr/lib/libmdp.mt8512.so", overlay: "usr/lib/libmdp.mt8512.so", type: :file},
        %{
          remote: "/usr/lib/libmdp_prot.mt8512.so",
          overlay: "usr/lib/libmdp_prot.mt8512.so",
          type: :file
        },
        %{remote: "/usr/lib/libmdppq.so", overlay: "usr/lib/libmdppq.so", type: :file},
        %{remote: "/usr/lib/libion.so", overlay: "usr/lib/libion.so", type: :file},
        # E-ink panel libraries (dlopen'd by libmdpd.so based on panel type)
        %{
          remote: "/usr/lib/libeink-EC060KH5.so",
          overlay: "usr/lib/libeink-EC060KH5.so",
          type: :file
        },
        %{
          remote: "/usr/lib/libeink-EC070KH2.so",
          overlay: "usr/lib/libeink-EC070KH2.so",
          type: :file
        },
        # NVRAM daemon and libraries
        %{remote: "/sbin/nvram_daemon", overlay: "sbin/nvram_daemon", type: :file},
        %{remote: "/lib/libnvram.so", overlay: "lib/libnvram.so", type: :file},
        %{remote: "/lib/libnvram_custom.so", overlay: "lib/libnvram_custom.so", type: :file},
        %{remote: "/lib/libfile_op.so", overlay: "lib/libfile_op.so", type: :file},
        # WiFi
        %{remote: "/lib/firmware", overlay: "lib/firmware", type: :directory},
        %{remote: "/usr/bin/wmt_loader", overlay: "usr/bin/wmt_loader", type: :file},
        %{remote: "/usr/bin/wmt_launcher", overlay: "usr/bin/wmt_launcher", type: :file},
        %{remote: "/etc/Wireless", overlay: "etc/Wireless", type: :directory},
        %{remote: "/etc/*wmt*", overlay: "etc", type: :glob},
        %{remote: "/etc/*WMT*", overlay: "etc", type: :glob}
      ]
    }
  }

  @doc """
  Returns the list of known device codenames.
  """
  @spec codenames() :: [String.t()]
  def codenames do
    Map.keys(@builtin_devices)
  end

  @doc """
  Returns the device configuration using the codename from application config.

  Reads `:kobo_firmware, :codename` from the application environment and
  delegates to `device!/1`. This is the primary entry point for libraries
  like `kobo_wifi` and `kobo_eink` that depend on `kobo_firmware`.

  Raises if `:codename` is not configured.

  ## Example

      # config/config.exs
      config :kobo_firmware, codename: "spa_colour"

      # At runtime:
      device = KoboFirmware.Manifest.device!()
      device.wifi.module_dir  #=> "/drivers/mt8113t-ntx/mt66xx"
  """
  @spec device!() :: device()
  def device! do
    case Application.get_env(:kobo_firmware, :codename) do
      nil ->
        raise ArgumentError,
              "Missing :codename in :kobo_firmware application config.\n\n" <>
                "Add to your config:\n\n" <>
                "    config :kobo_firmware, codename: \"spa_colour\"\n\n" <>
                "Known devices: #{codenames() |> Enum.map_join(", ", &inspect/1)}"

      codename ->
        device!(codename)
    end
  end

  @doc """
  Returns the full device configuration for the given codename.

  Looks up built-in defaults first, then merges any overrides from
  application config (`:kobo_firmware, :device`). If the app config
  specifies a matching codename, its keys override the built-in values.

  Raises if the codename is unknown and no app config provides it.
  """
  @spec device!(String.t()) :: device()
  def device!(codename) do
    builtin = Map.get(@builtin_devices, codename)
    app_override = Application.get_env(:kobo_firmware, :device)

    case {builtin, app_override} do
      {nil, nil} ->
        known = codenames() |> Enum.map_join(", ", &inspect/1)

        Mix.raise(
          "Unknown device codename: #{inspect(codename)}\n" <>
            "Known devices: #{known}\n\n" <>
            "Either use a built-in codename or configure the device in your config:\n\n" <>
            "    config :kobo_firmware, :device, %{\n" <>
            "      codename: #{inspect(codename)},\n" <>
            "      name: \"My Kobo\",\n" <>
            "      kernel_version: \"4.9.77\",\n" <>
            "      ...\n" <>
            "    }"
        )

      {nil, %{codename: ^codename} = override} ->
        validate_device!(override)

      {defaults, %{codename: ^codename} = override} ->
        Map.merge(defaults, override) |> validate_device!()

      {defaults, _no_match} ->
        defaults
    end
  end

  @required_keys [
    :codename,
    :name,
    :product,
    :kernel_version,
    :root_partition,
    :onboard_partition,
    :init_bin_partition,
    :touch_device,
    :init_path,
    :kernel_modules,
    :nerves_system,
    :entries,
    :wifi,
    :eink
  ]

  defp validate_device!(device) do
    missing = Enum.filter(@required_keys, &(not Map.has_key?(device, &1)))

    if missing != [] do
      Mix.raise(
        "Device config for #{inspect(device[:codename])} is missing required keys: " <>
          inspect(missing)
      )
    end

    device
  end
end
