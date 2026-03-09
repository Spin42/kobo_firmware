defmodule Mix.Tasks.Kobo.Install do
  @shortdoc "Installs Nerves firmware on a stock Kobo e-reader"

  @moduledoc """
  Performs the initial installation of Nerves firmware on a stock Kobo e-reader
  over SSH. This is a one-time setup — subsequent updates use `mix upload`.

  This task:

  1. Backs up the Kobo's current OS partition to the host
  2. Mounts the onboard storage and creates the `.nerves/` directory structure
  3. Uploads kernel modules from Nerves build artifacts
  4. Uploads the firmware image to `.nerves/<image-name>` on onboard storage
  5. Installs the bundled `init-nerves` script as `/bin/init` on the Kobo,
     with device-specific paths and the image location baked in

  The partition backup is saved to the host machine (not the Kobo) so it can
  be used for fastboot recovery if the device is bricked.

  ## Usage

      MIX_TARGET=nerves_system_kobo_clara_colour mix kobo.install --host 192.168.1.42 --device spa_colour
      MIX_TARGET=nerves_system_kobo_clara_colour mix kobo.install --host kobo.local --device spa_colour --password secret
      MIX_TARGET=nerves_system_kobo_clara_colour mix kobo.install --host kobo.local --device spa_colour --image-name custom.img

  ## Options

    * `--host` - (required) hostname or IP address of the Kobo
    * `--device` - (required) device codename (e.g. "spa_colour")
    * `--password` - root password for SSH (if needed; omit for key-based auth)
    * `--image-name` - firmware image filename (default: "nerves-kobo.img")
    * `--backup-dir` - local directory for partition backups (default: "backups")
    * `--skip-backup` - skip the partition backup step
    * `--skip-modules` - skip uploading kernel modules

  ## Prerequisites

    * SSH access to the Kobo (e.g. via a KoboRoot.tgz hack that installs dropbear)
    * `sshpass` installed if using password authentication
    * A firmware image built with `mix kobo.setup`
    * Nerves system artifacts available (for kernel modules)
  """

  use Mix.Task

  alias KoboFirmware.{SSH, Manifest}

  @onboard_mount "/mnt/onboard"
  @nerves_dir ".nerves"
  @boot_images ["tap-to-boot.raw.gz", "booting-nerves.raw.gz"]

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} =
      OptionParser.parse(args,
        strict: [
          host: :string,
          device: :string,
          password: :string,
          image_name: :string,
          backup_dir: :string,
          skip_backup: :boolean,
          skip_modules: :boolean
        ]
      )

    host = opts[:host] || Mix.raise("--host is required (Kobo hostname or IP)")
    codename = opts[:device] || Mix.raise("--device is required (e.g. spa_colour)")
    password = opts[:password]
    image_name = opts[:image_name] || "nerves-kobo.img"
    backup_dir = opts[:backup_dir] || "backups"
    skip_backup? = opts[:skip_backup] || false
    skip_modules? = opts[:skip_modules] || false

    device = Manifest.device!(codename)
    ssh_opts = if password, do: [password: password], else: []

    Mix.shell().info([:cyan, "Device: ", :reset, "#{device.name} (#{device.codename})"])

    # Verify firmware image exists
    unless File.exists?(image_name) do
      Mix.raise(
        "Firmware image not found: #{image_name}\n" <>
          "Build it first with: mix kobo.setup --host #{host} --device #{codename}"
      )
    end

    image_size = File.stat!(image_name).size

    # Step 1: Connect
    step("Connecting to Kobo at #{host}") do
      {:ok, session} = SSH.connect(host, ssh_opts)
      SSH.test_connection!(session)
      session
    end
    |> then(fn session ->
      try do
        # Step 2: Backup OS partition to host
        unless skip_backup? do
          step("Backing up OS partition #{device.root_partition} to #{backup_dir}/") do
            backup_partition(session, device, backup_dir)
          end
        end

        # Step 3: Mount onboard storage and prepare directory structure
        step("Preparing onboard storage") do
          prepare_onboard(session, device)
        end

        # Step 4: Upload kernel modules
        unless skip_modules? do
          step("Uploading kernel modules") do
            upload_kernel_modules(session, device)
          end
        end

        # Step 5: Upload boot screen images
        step("Uploading boot screen images") do
          upload_boot_images(session)
        end

        # Step 6: Upload firmware image
        step("Uploading firmware image (#{format_size(image_size)})") do
          upload_firmware_image(session, image_name)
        end

        # Step 7: Install init-nerves
        step("Installing init-nerves as #{device.init_path}") do
          install_init_nerves(session, device, image_name)
        end
      after
        SSH.close(session)
      end
    end)

    Mix.shell().info([
      "\n",
      :green,
      "Installation complete!",
      :reset,
      "\n\n",
      "The Kobo will boot into Nerves on next restart if the screen is\n",
      "tapped within 10 seconds of boot.\n\n",
      "Subsequent firmware updates can be deployed with: mix upload\n\n",
      "To reboot now, run:\n",
      "  ssh root@#{host} reboot\n"
    ])
  end

  # -- Step implementations --

  defp backup_partition(session, device, backup_dir) do
    root_partition = device.root_partition

    File.mkdir_p!(backup_dir)

    partition_name = root_partition |> String.split("/") |> List.last()
    timestamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d_%H%M%S")
    backup_file = Path.join(backup_dir, "#{partition_name}_#{timestamp}.img")

    Mix.shell().info(
      "  Dumping #{root_partition} to onboard storage, then downloading via HTTP..."
    )

    Mix.shell().info("  Saving to: #{backup_file}")

    progress = fn bytes_so_far, total_bytes ->
      pct = div(bytes_so_far * 100, max(total_bytes, 1))

      IO.write(
        "\r  Downloading: #{format_size(bytes_so_far)} / #{format_size(total_bytes)} (#{pct}%)"
      )
    end

    SSH.stream_download!(session, root_partition, backup_file, on_progress: progress)
    # Newline after the \r progress line
    IO.write("\n")

    actual_size = File.stat!(backup_file).size

    if actual_size == 0 do
      File.rm!(backup_file)
      Mix.raise("Partition backup failed — empty file received")
    end

    Mix.shell().info("  Backup saved: #{backup_file} (#{format_size(actual_size)})")
  end

  defp prepare_onboard(session, device) do
    onboard_partition = device.onboard_partition
    kernel_version = device.kernel_version

    # Ensure onboard storage is mounted
    SSH.run!(
      session,
      "mountpoint -q #{@onboard_mount} || mount #{onboard_partition} #{@onboard_mount}"
    )

    # Create .nerves directory structure for kernel modules
    module_dirs =
      device.kernel_modules
      |> Enum.map(fn {_name, rel_path} ->
        Path.dirname("#{@onboard_mount}/#{@nerves_dir}/modules/#{kernel_version}/#{rel_path}")
      end)
      |> Enum.uniq()
      |> Enum.join(" ")

    SSH.run!(session, "mkdir -p #{module_dirs}")

    Mix.shell().info("  Created #{@onboard_mount}/#{@nerves_dir}/ directory structure")
  end

  defp upload_kernel_modules(session, device) do
    kernel_version = device.kernel_version

    for {name, rel_path} <- device.kernel_modules do
      local_path = find_kernel_module(device, rel_path)
      remote_path = "#{@onboard_mount}/#{@nerves_dir}/modules/#{kernel_version}/#{rel_path}"

      Mix.shell().info("  Uploading #{name}.ko")
      SSH.upload!(session, local_path, remote_path)
    end
  end

  defp upload_boot_images(session) do
    @boot_images
    |> Enum.each(fn image_name ->
      local_path = find_priv_file(image_name)
      remote_path = "#{@onboard_mount}/#{@nerves_dir}/#{image_name}"

      Mix.shell().info("  Uploading #{image_name}")
      SSH.upload!(session, local_path, remote_path)
    end)
  end

  defp find_priv_file(filename) do
    app_path = Application.app_dir(:kobo_firmware, "priv/#{filename}")

    if File.exists?(app_path) do
      app_path
    else
      # Fallback for development: resolve relative to this source file
      fallback = Path.expand("../../../../priv/#{filename}", __DIR__)

      unless File.exists?(fallback) do
        Mix.raise("Boot image not found: #{filename}\nSearched: #{app_path}, #{fallback}")
      end

      fallback
    end
  end

  defp find_kernel_module(device, rel_path) do
    kernel_version = device.kernel_version
    nerves_system_name = device.nerves_system

    # Look for the module in Nerves system artifacts
    nerves_system = System.get_env("NERVES_SYSTEM")

    search_paths =
      [
        # Standard Nerves system artifact location
        nerves_system &&
          Path.join([nerves_system, "target", "lib", "modules", kernel_version, rel_path]),
        # Common development path
        Path.expand(
          "~/.nerves/artifacts/#{nerves_system_name}-portable-*/target/lib/modules/#{kernel_version}/#{rel_path}"
        ),
        # Direct project path
        Path.expand(
          "../../../#{nerves_system_name}/.nerves/artifacts/#{nerves_system_name}-portable-*/target/lib/modules/#{kernel_version}/#{rel_path}"
        )
      ]
      |> Enum.reject(&is_nil/1)

    # Try exact paths first, then globs
    Enum.find_value(search_paths, fn path ->
      if String.contains?(path, "*") do
        case Path.wildcard(path) do
          [found | _] -> found
          [] -> nil
        end
      else
        if File.exists?(path), do: path
      end
    end) ||
      Mix.raise(
        "Kernel module not found: #{rel_path}\n" <>
          "Searched:\n" <>
          Enum.map_join(search_paths, "\n", &("  - " <> &1)) <>
          "\n\nEnsure NERVES_SYSTEM is set or the Nerves system artifacts are available."
      )
  end

  defp upload_firmware_image(session, image_name) do
    remote_path = "#{@onboard_mount}/#{@nerves_dir}/#{image_name}"
    local_size = File.stat!(image_name).size

    Mix.shell().info("  Uploading #{image_name} -> #{remote_path} via HTTP")

    SSH.stream_upload!(session, image_name, remote_path, timeout: 1_800_000)

    Mix.shell().info("  Upload complete (#{format_size(local_size)})")
  end

  defp install_init_nerves(session, device, image_name) do
    init_path = device.init_path
    init_backup = "#{init_path}.stock"

    # Read the init-nerves template from priv/ and substitute placeholders
    template_path = Application.app_dir(:kobo_firmware, "priv/init-nerves")

    template =
      if File.exists?(template_path) do
        File.read!(template_path)
      else
        # Fallback for development: resolve relative to this source file
        fallback =
          Path.expand("../../../../priv/init-nerves", __DIR__)

        unless File.exists?(fallback) do
          Mix.raise("init-nerves template not found at #{template_path} or #{fallback}")
        end

        File.read!(fallback)
      end

    image_path = "#{@nerves_dir}/#{image_name}"
    modules_dir = "#{@nerves_dir}/modules/#{device.kernel_version}"

    script =
      template
      |> String.replace("@@IMAGE_PATH@@", image_path)
      |> String.replace("@@MODULES_DIR@@", modules_dir)
      |> String.replace("@@ROOT_DEV@@", device.root_partition)
      |> String.replace("@@ONBOARD_DEV@@", device.onboard_partition)
      |> String.replace("@@PUSH_DEV@@", device.touch_device)

    Mix.shell().info("  Image path baked into init script: #{image_path}")

    # Write the rendered script to a temp file for upload
    tmp_path = Path.join(System.tmp_dir!(), "init-nerves")
    File.write!(tmp_path, script)

    try do
      # Back up stock init if not already backed up
      case SSH.run(session, "test -f '#{init_backup}' && echo exists || echo missing") do
        {:ok, "missing"} ->
          Mix.shell().info("  Backing up #{init_path} -> #{init_backup}")
          SSH.run!(session, "cp '#{init_path}' '#{init_backup}'")

        {:ok, "exists"} ->
          Mix.shell().info("  #{init_backup} already exists, skipping backup")

        _ ->
          :ok
      end

      # Upload and install
      Mix.shell().info("  Uploading init-nerves -> #{init_path}")
      SSH.upload!(session, tmp_path, init_path)
      SSH.run!(session, "chmod 755 '#{init_path}'")
    after
      File.rm(tmp_path)
    end

    Mix.shell().info("  init-nerves installed as #{init_path}")
  end

  # -- Helpers --

  defp step(message, do: block) do
    Mix.shell().info(["\n", :cyan, "==> ", :reset, message])
    block
  end

  defp format_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_size(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"

  defp format_size(bytes) when bytes < 1024 * 1024 * 1024,
    do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"

  defp format_size(bytes), do: "#{Float.round(bytes / (1024 * 1024 * 1024), 2)} GB"
end
