# KoboFirmware

Mix tasks to automate the one-time setup and installation of
[Nerves](https://nerves-project.org/) firmware on Kobo e-readers.
After the initial install, the standard `mix firmware` + `mix upload`
workflow handles ongoing development.

## How it works

Stock Kobo e-readers run Linux from an internal eMMC. This package
automates three things:

1. **Blob extraction** — proprietary binaries for e-ink and WiFi are
   copied from the running Kobo over SSH and baked into the Nerves
   rootfs overlay at build time, so the firmware image is self-contained.

2. **Partition backup** — the stock OS partition is streamed to the host
   machine via `dd` over SSH, giving you a recovery image in case
   anything goes wrong.

3. **Init replacement** — a small shell script (`init-nerves`) replaces
   the device's stock init (`/sbin/init` on `spa_colour`; see each
   device's `init_path` in the manifest). At boot it waits 10 seconds for
   a touchscreen tap; if detected, it loop-mounts the Nerves image from
   the onboard FAT32 storage, loads `squashfs.ko` and `f2fs.ko`, and
   `pivot_root`s into Nerves. If no tap is detected, the stock Kobo OS
   boots normally.

## Supported devices

Each Kobo model is identified by a codename. Built-in devices:

| Codename       | Model              | Product      | SoC     | Kernel  |
|----------------|--------------------|--------------|---------|---------|
| `spa_colour`   | Kobo Clara Colour  | `spaColour`  | MT8113  | 4.9.77  |

The *Product* column is the name the stock OS reports via
`/bin/kobo_config.sh`. Both mix tasks verify it as a pre-flight check and
refuse to run a device profile against hardware that reports a different
product, so a wrong `--device` flag can't back up the wrong partition or
replace the wrong init binary.

Contributions of new device manifests are welcome.

## Prerequisites

- A Kobo e-reader with SSH access (e.g. via a `KoboRoot.tgz` hack that
  installs dropbear)
- The Kobo connected to the same network as the build machine
- A Nerves project with a matching system for the device
- `sshpass` installed if using password authentication
- `fwup` installed for firmware image generation

## Installation

Add `kobo_firmware` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:kobo_firmware, github: "Spin42/kobo_firmware"}
  ]
end
```

## Workflow

### 1. Setup (one-time)

Extracts proprietary blobs from the stock Kobo into `rootfs_overlay/` and
builds the initial firmware image:

```sh
MIX_TARGET=nerves_system_kobo_clara_colour \
  mix kobo.setup --host 192.168.1.42 --device spa_colour
```

Options:

| Flag             | Description                              | Default            |
|------------------|------------------------------------------|--------------------|
| `--host`         | Kobo hostname or IP (required)           |                    |
| `--device`       | Device codename (required)               |                    |
| `--password`     | Root password for SSH                    | key-based auth     |
| `--skip-blobs`   | Skip blob extraction (reuse existing)    | `false`            |
| `--image-name`   | Output image filename                    | `nerves-kobo.img`  |
| `--overlay-dir`  | Path to rootfs overlay directory         | `rootfs_overlay`   |

This produces a `nerves-kobo.img` file ready for deployment.

### 2. Install (one-time)

Backs up the Kobo's OS partition, uploads the firmware image and kernel
modules, and installs `init-nerves` as the device's stock init
(e.g. `/sbin/init` on `spa_colour`):

```sh
MIX_TARGET=nerves_system_kobo_clara_colour \
  mix kobo.install --host 192.168.1.42 --device spa_colour
```

Options:

| Flag              | Description                             | Default            |
|-------------------|-----------------------------------------|--------------------|
| `--host`          | Kobo hostname or IP (required)          |                    |
| `--device`        | Device codename (required)              |                    |
| `--password`      | Root password for SSH                   | key-based auth     |
| `--image-name`    | Firmware image filename                 | `nerves-kobo.img`  |
| `--backup-dir`    | Local directory for partition backups   | `backups`          |
| `--skip-backup`   | Skip the partition backup step          | `false`            |
| `--skip-modules`  | Skip uploading kernel modules           | `false`            |
| `--skip-firmware` | Skip uploading the firmware image       | `false`            |
| `--reinstall`     | Allow re-running over an existing install | `false`          |

The install is recoverable: every artifact is staged under
`/mnt/onboard/.nerves/staging/`, sha256-verified end-to-end, then
atomically promoted. The init swap is the last step, so any failure
earlier in the run leaves the device booting stock. Completion is marked
by a `nerves.ok` sentinel that the `init-nerves` script also gates on.

After installation, reboot the Kobo:

```sh
ssh root@192.168.1.42 reboot
```

Tap the touchscreen within 10 seconds of boot when the led is blinking to start Nerves.
Without a tap, the stock Kobo OS boots normally.

### 3. Ongoing development

Once Nerves is running on the device, use the standard workflow:

```sh
mix firmware    # build a new .fw file
mix upload      # push to the running device via nerves_ssh
```

No need to run `mix kobo.setup` or `mix kobo.install` again.

## Overriding the device manifest

If the built-in manifest for your device is incomplete or wrong, you can
override it from your project's config. Any keys you provide are merged
on top of the built-in defaults for that codename:

```elixir
# config/config.exs
config :kobo_firmware, :device, %{
  codename: "spa_colour",
  entries: [
    %{remote: "/usr/bin/mdpd", overlay: "usr/bin/mdpd", type: :file},
    %{remote: "/lib/my_custom_blob.so", overlay: "lib/my_custom_blob.so", type: :file}
    # ...
  ]
}
```

To add a completely new device that isn't built-in, provide the full
device map:

```elixir
config :kobo_firmware, :device, %{
  codename: "my_kobo",
  name: "Kobo Something",
  kernel_version: "5.4.0",
  root_partition: "/dev/mmcblk0p10",
  onboard_partition: "/dev/mmcblk0p12",
  touch_device: "/dev/input/event1",
  kernel_modules: [
    {"squashfs", "kernel/fs/squashfs/squashfs.ko"},
    {"f2fs", "kernel/fs/f2fs/f2fs.ko"}
  ],
  nerves_system: "nerves_system_my_kobo",
  entries: [
    %{remote: "/usr/bin/mdpd", overlay: "usr/bin/mdpd", type: :file}
    # ...
  ]
}
```

## What gets extracted (spa_colour)

The built-in `spa_colour` manifest extracts these files:

**E-ink display:**
- `/usr/bin/mdpd`
- `/sbin/nvram_daemon`
- `/lib/libnvram.so`
- `/lib/libnvram_custom.so`

**WiFi:**
- `/lib/firmware/*` (wireless firmware blobs)
- `/usr/bin/wmt_loader`
- `/usr/bin/wmt_launcher`
- `/etc/Wireless/`
- `/etc/*wmt*`, `/etc/*WMT*` (WMT configuration)

## On-device layout

Everything deployed to the Kobo lives on the onboard FAT32 storage
(mounted at `/mnt/onboard`) under a `.nerves/` directory:

```
/mnt/onboard/.nerves/
├── nerves-kobo.img                      # firmware image (loop-mounted at boot)
├── init-nerves                          # rendered init script (source for /sbin/init)
├── checksums.txt                        # sha256 of every promoted artifact
├── nerves.ok                            # install sentinel — init-nerves refuses to boot without it
└── modules/<kernel-version>/kernel/fs/
    ├── squashfs/squashfs.ko
    └── f2fs/f2fs.ko
```

During an install, a `staging/` subdirectory mirrors this layout —
artifacts land there first, are sha256-verified, then promoted.

## Recovery

The partition backup created by `mix kobo.install` is saved to `backups/`
on the host machine (timestamped, e.g. `mmcblk0p10_20260309_143012.img`).
This can be flashed back via fastboot if the device is bricked.

The stock init is also preserved on the Kobo during installation,
saved next to the original (e.g. `/sbin/init.stock` on `spa_colour`).
To restore from a recovery shell:

```sh
mv /sbin/init.stock /sbin/init
```

## License

MIT
