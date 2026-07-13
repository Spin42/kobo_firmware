defmodule Mix.Tasks.Kobo.Setup do
  @shortdoc "One-time setup: extracts Kobo blobs and builds the initial firmware image"

  @moduledoc """
  One-time project setup for Kobo Nerves development.

  Connects to a stock Kobo over SSH, extracts proprietary firmware blobs
  into the project's `rootfs_overlay`, and builds the initial Nerves
  firmware image. After this setup and `mix kobo.install`, subsequent
  builds use the standard `mix firmware` + `mix upload` workflow.

  This task:

  1. Connects to the Kobo over SSH (interactive pty session)
  2. Verifies the connected device reports the product name expected for
     `--device` (via `/bin/kobo_config.sh`), refusing to continue on mismatch
  3. Extracts firmware blobs and binaries into the project's `rootfs_overlay`
  4. Builds the Nerves firmware with `mix firmware` and `mix firmware.image`

  The resulting `.img` file can then be deployed with `mix kobo.install`.

  ## Usage

      MIX_TARGET=nerves_system_kobo_clara_colour mix kobo.setup --host 192.168.1.42 --device spa_colour
      MIX_TARGET=nerves_system_kobo_clara_colour mix kobo.setup --host kobo.local --device spa_colour --password secret

  ## Options

    * `--host` - (required) hostname or IP address of the Kobo
    * `--device` - (required) device codename (e.g. "spa_colour")
    * `--password` - root password for SSH (if needed; omit for key-based auth)
    * `--skip-blobs` - skip extracting blobs (use existing rootfs_overlay)
    * `--image-name` - output image filename (default: "nerves-kobo.img")
    * `--overlay-dir` - rootfs_overlay path (default: "rootfs_overlay")

  ## Prerequisites

    * SSH access to the Kobo (e.g. via a KoboRoot.tgz hack that installs dropbear)
    * `sshpass` installed if using password authentication
    * `fwup` installed for firmware image generation
    * A Nerves project with a matching Nerves system for the device
  """

  use Mix.Task

  alias KoboFirmware.{SSH, Manifest, DeviceIdentity}

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} =
      OptionParser.parse(args,
        strict: [
          host: :string,
          device: :string,
          password: :string,
          skip_blobs: :boolean,
          image_name: :string,
          overlay_dir: :string
        ]
      )

    host = opts[:host] || Mix.raise("--host is required (Kobo hostname or IP)")
    codename = opts[:device] || Mix.raise("--device is required (e.g. spa_colour)")
    password = opts[:password]
    skip_blobs? = opts[:skip_blobs] || false
    image_name = opts[:image_name] || "nerves-kobo.img"
    overlay_dir = opts[:overlay_dir] || "rootfs_overlay"

    device = Manifest.device!(codename)
    ssh_opts = if password, do: [password: password], else: []

    Mix.shell().info([:cyan, "Device: ", :reset, "#{device.name} (#{device.codename})"])

    unless skip_blobs? do
      # Step 1: Connect and test SSH
      step("Connecting to Kobo at #{host}") do
        {:ok, session} = SSH.connect(host, ssh_opts)
        SSH.test_connection!(session)
        session
      end
      |> then(fn session ->
        try do
          # Step 2: Confirm the connected device matches --device before
          # extracting blobs — wrong-device blobs would poison the build.
          step("Verifying device identity") do
            product = DeviceIdentity.verify!(session, device)
            Mix.shell().info("  Device identity confirmed: #{product}")
          end

          # Step 3: Extract firmware blobs into rootfs_overlay
          step("Extracting firmware blobs into #{overlay_dir}") do
            extract_blobs(session, overlay_dir, device)
          end
        after
          SSH.close(session)
        end
      end)
    end

    # Step 4: Build firmware
    step("Building Nerves firmware") do
      build_firmware(image_name)
    end

    Mix.shell().info([
      "\n",
      :green,
      "Setup complete! ",
      :reset,
      "Firmware image built: #{image_name}\n\n",
      "Next step — install on the Kobo:\n",
      "  mix kobo.install --host #{host} --device #{codename}",
      if(password, do: " --password <password>", else: ""),
      "\n\n",
      "After installation, subsequent updates use the standard Nerves flow:\n",
      "  mix firmware && mix upload\n"
    ])
  end

  # -- Step implementations --

  defp extract_blobs(session, overlay_dir, device) do
    overlay_dir = Path.expand(overlay_dir)

    for entry <- device.entries do
      local_dest = Path.join(overlay_dir, entry.overlay)

      case entry.type do
        :file ->
          Mix.shell().info("  Copying #{entry.remote}")
          SSH.download!(session, entry.remote, local_dest)
          File.chmod!(local_dest, 0o755)

        :directory ->
          Mix.shell().info("  Copying directory #{entry.remote}")
          SSH.download_recursive!(session, entry.remote, local_dest)

        :glob ->
          Mix.shell().info("  Copying glob #{entry.remote}")
          copy_glob(session, entry.remote, local_dest)
      end
    end

    Mix.shell().info("  Blobs extracted to #{overlay_dir}")
  end

  defp copy_glob(session, pattern, local_dest) do
    case SSH.run(session, "ls -1 #{pattern} 2>/dev/null") do
      {:ok, ""} ->
        Mix.shell().info("    No matches for #{pattern}")

      {:ok, output} ->
        File.mkdir_p!(local_dest)

        output
        |> String.split("\n", trim: true)
        |> Enum.each(fn remote_file ->
          filename = Path.basename(remote_file)
          dest = Path.join(local_dest, filename)

          case SSH.run(session, "test -d #{remote_file} && echo dir || echo file") do
            {:ok, "dir"} ->
              SSH.download_recursive!(session, remote_file, dest)

            _ ->
              SSH.download!(session, remote_file, dest)
          end
        end)

      {:error, _} ->
        Mix.shell().info("    No matches for #{pattern}")
    end
  end

  defp build_firmware(image_name) do
    Mix.shell().info("  Running mix firmware...")
    Mix.Task.run("firmware", [])

    Mix.shell().info("  Running mix firmware.image...")
    Mix.Task.run("firmware.image", [image_name])
  end

  # -- Helpers --

  defp step(message, do: block) do
    Mix.shell().info(["\n", :cyan, "==> ", :reset, message])
    block
  end
end
