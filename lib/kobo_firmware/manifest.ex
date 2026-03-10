defmodule KoboFirmware.Manifest do
  @moduledoc """
  Device-specific configuration and blob manifests for Kobo e-readers.

  Each supported device is identified by a codename (e.g. `"spa_colour"` for
  the Kobo Clara Colour). The manifest defines which proprietary files to
  extract from the stock OS, plus hardware details like partition layout and
  kernel version.

  ## Built-in devices

  | Codename       | Model              | Kernel  |
  |----------------|--------------------|---------|
  | `spa_colour`   | Kobo Clara Colour  | 4.9.77  |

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

  @type device :: %{
          codename: String.t(),
          name: String.t(),
          kernel_version: String.t(),
          root_partition: String.t(),
          onboard_partition: String.t(),
          init_bin_partition: String.t(),
          touch_device: String.t(),
          init_path: String.t(),
          kernel_modules: [{String.t(), String.t()}],
          nerves_system: String.t(),
          entries: [entry()]
        }

  @builtin_devices %{
    "spa_colour" => %{
      codename: "spa_colour",
      name: "Kobo Clara Colour",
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
    :kernel_version,
    :root_partition,
    :onboard_partition,
    :init_bin_partition,
    :touch_device,
    :init_path,
    :kernel_modules,
    :nerves_system,
    :entries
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
