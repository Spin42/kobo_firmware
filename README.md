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

2. **Partition backup** — the stock OS partition (`/dev/mmcblk0p10`) is
   streamed to the host machine via `dd` over SSH, giving you a recovery
   image in case anything goes wrong.

3. **Init replacement** — a small shell script (`init-nerves`) replaces
   `/bin/init` on the Kobo. At boot it waits 10 seconds for a power
   button press; if detected, it loop-mounts the Nerves image from the
   onboard FAT32 storage, loads `squashfs.ko` and `f2fs.ko`, and
   `pivot_root`s into Nerves. If no button press is detected, the stock
   Kobo OS boots normally.

## Prerequisites

- A Kobo e-reader with SSH access (e.g. via a `KoboRoot.tgz` hack that
  installs dropbear)
- The Kobo connected to the same network as the build machine
- A Nerves project targeting `nerves_system_kobo_clara_colour`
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
  mix kobo.setup --host 192.168.1.42
```

Options:

| Flag             | Description                              | Default            |
|------------------|------------------------------------------|--------------------|
| `--host`         | Kobo hostname or IP (required)           |                    |
| `--password`     | Root password for SSH                    | key-based auth     |
| `--skip-blobs`   | Skip blob extraction (reuse existing)    | `false`            |
| `--image-name`   | Output image filename                    | `nerves-kobo.img`  |
| `--overlay-dir`  | Path to rootfs overlay directory         | `rootfs_overlay`   |

This produces a `nerves-kobo.img` file ready for deployment.

### 2. Install (one-time)

Backs up the Kobo's OS partition, uploads the firmware image and kernel
modules, and installs `init-nerves` as `/bin/init`:

```sh
MIX_TARGET=nerves_system_kobo_clara_colour \
  mix kobo.install --host 192.168.1.42
```

Options:

| Flag              | Description                             | Default            |
|-------------------|-----------------------------------------|--------------------|
| `--host`          | Kobo hostname or IP (required)          |                    |
| `--password`      | Root password for SSH                   | key-based auth     |
| `--image-name`    | Firmware image filename                 | `nerves-kobo.img`  |
| `--backup-dir`    | Local directory for partition backups   | `backups`          |
| `--skip-backup`   | Skip the partition backup step          | `false`            |
| `--skip-modules`  | Skip uploading kernel modules           | `false`            |

After installation, reboot the Kobo:

```sh
ssh root@192.168.1.42 reboot
```

Press the power button within 10 seconds of boot to start Nerves.
Without a button press, the stock Kobo OS boots normally.

### 3. Ongoing development

Once Nerves is running on the device, use the standard workflow:

```sh
mix firmware    # build a new .fw file
mix upload      # push to the running device via nerves_ssh
```

No need to run `mix kobo.setup` or `mix kobo.install` again.

## What gets extracted

The `KoboFirmware.Manifest` module defines the files copied from the
stock Kobo during setup:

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
(`/dev/mmcblk0p12`, mounted at `/mnt/onboard`) under a `.nerves/`
directory:

```
/mnt/onboard/.nerves/
├── nerves-kobo.img                      # firmware image (loop-mounted at boot)
└── modules/4.9.77/kernel/fs/
    ├── squashfs/squashfs.ko
    └── f2fs/f2fs.ko
```

## Recovery

The partition backup created by `mix kobo.install` is saved to `backups/`
on the host machine (timestamped, e.g. `mmcblk0p10_20260309_143012.img`).
This can be flashed back via fastboot if the device is bricked.

The stock `/bin/init` is also preserved as `/bin/init.stock` on the Kobo
during installation.

## License

MIT
