defmodule Mix.Tasks.Kobo.Install do
  @shortdoc "Installs Nerves firmware on a stock Kobo e-reader"

  @moduledoc """
  Performs the initial installation of Nerves firmware on a stock Kobo e-reader
  over SSH. This is a one-time setup — subsequent updates use `mix upload`.

  The install is recoverable: every artifact is uploaded to a staging area on
  the Kobo, sha256-verified against the host, then atomically promoted into
  place. The stock init at `device.init_path` is only swapped after every
  prerequisite has been verified, so any failure earlier in the run leaves the
  device booting stock.

  Steps, in order:

  1. Connect over SSH, verify the connected device reports the product name
     expected for `--device` (via `/bin/kobo_config.sh`), and check for an
     existing install sentinel
  2. Back up the OS partition to the host (skip with `--skip-backup`); verify
     by re-reading sha256 on the device and comparing to the local hash
  3. Mount onboard storage and prepare a clean staging directory
  4. Upload kernel modules into staging, verifying each with sha256
  5. Upload the firmware image into staging, verifying with sha256
  6. Render and upload `init-nerves` into staging, verifying with sha256
  7. Write `staging/checksums.txt` listing every staged artifact
  8. Promote staged artifacts into their final locations under
     `/mnt/onboard/.nerves/` (per-file `mv`, idempotent on retry)
  9. Atomically swap `device.init_path` (point of no return)
  10. Write the `nerves.ok` sentinel with install metadata

  ## Usage

      MIX_TARGET=nerves_system_kobo_clara_colour mix kobo.install --host 192.168.1.42 --device spa_colour
      MIX_TARGET=nerves_system_kobo_clara_colour mix kobo.install --host kobo.local --device spa_colour --password secret
      MIX_TARGET=nerves_system_kobo_clara_colour mix kobo.install --host kobo.local --device spa_colour --reinstall

  ## Options

    * `--host` - (required) hostname or IP address of the Kobo
    * `--device` - (required) device codename (e.g. "spa_colour")
    * `--password` - root password for SSH (if needed; omit for key-based auth)
    * `--image-name` - firmware image filename (default: "nerves-kobo.img")
    * `--backup-dir` - local directory for partition backups (default: "backups")
    * `--skip-backup` - skip the partition backup step
    * `--skip-modules` - skip uploading kernel modules (partial deploy)
    * `--skip-firmware` - skip uploading the firmware image (partial deploy)
    * `--reinstall` - allow re-running over an existing install (overwrites sentinel)

  Note: `--skip-modules` and `--skip-firmware` produce a *partial deploy* — the
  init swap and sentinel write are skipped, since the install is incomplete by
  definition. Use them only for development iteration on an already-installed
  device.

  ## Recovery

  If something fails before step 9, the Kobo still boots stock — re-run the
  task. If step 9 itself fails, `device.init_path.stock` is preserved; from a
  recovery shell:

      mv <init_path>.stock <init_path>

  ## Prerequisites

    * SSH access to the Kobo (e.g. via a KoboRoot.tgz hack that installs dropbear)
    * `sshpass` installed if using password authentication
    * A firmware image built with `mix kobo.setup`
    * Nerves system artifacts available (for kernel modules)
  """

  use Mix.Task

  alias KoboFirmware.{SSH, Manifest, Checksum, DeviceIdentity}

  @onboard_mount "/mnt/onboard"
  @nerves_dir ".nerves"
  @staging_subdir "staging"
  @sentinel_filename "nerves.ok"
  @init_staged_filename "init-nerves"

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
          skip_modules: :boolean,
          skip_firmware: :boolean,
          reinstall: :boolean
        ]
      )

    host = opts[:host] || Mix.raise("--host is required (Kobo hostname or IP)")
    codename = opts[:device] || Mix.raise("--device is required (e.g. spa_colour)")
    password = opts[:password]
    image_name = opts[:image_name] || "nerves-kobo.img"
    backup_dir = opts[:backup_dir] || "backups"
    skip_backup? = opts[:skip_backup] || false
    skip_modules? = opts[:skip_modules] || false
    skip_firmware? = opts[:skip_firmware] || false
    reinstall? = opts[:reinstall] || false

    partial? = skip_modules? or skip_firmware?

    device = Manifest.device!(codename)
    ssh_opts = if password, do: [password: password], else: []

    Mix.shell().info([:cyan, "Device: ", :reset, "#{device.name} (#{device.codename})"])

    unless skip_firmware? or File.exists?(image_name) do
      Mix.raise(
        "Firmware image not found: #{image_name}\n" <>
          "Build it first with: mix kobo.setup --host #{host} --device #{codename}"
      )
    end

    if partial? do
      Mix.shell().info([
        :yellow,
        "  Partial deploy: --skip-modules / --skip-firmware in effect.\n",
        "  ",
        device.init_path,
        " will not be swapped and the install sentinel will not be written.",
        :reset
      ])
    end

    session =
      step("Connecting to Kobo at #{host}") do
        {:ok, session} = SSH.connect(host, ssh_opts)
        SSH.test_connection!(session)
        session
      end

    try do
      step("Pre-flight checks") do
        product = DeviceIdentity.verify!(session, device)
        Mix.shell().info("  Device identity confirmed: #{product}")
        precheck_already_installed!(session, device, reinstall?)
      end

      unless skip_backup? do
        step("Backing up OS partition #{device.root_partition} to #{backup_dir}/") do
          backup_partition!(session, device, backup_dir)
        end
      end

      step("Preparing onboard storage and staging area") do
        prepare_onboard!(session, device)
      end

      module_artifacts =
        if skip_modules? do
          []
        else
          step("Uploading kernel modules to staging") do
            upload_kernel_modules!(session, device)
          end
        end

      image_artifact =
        if skip_firmware? do
          nil
        else
          image_size = File.stat!(image_name).size

          step("Uploading firmware image to staging (#{format_size(image_size)})") do
            upload_firmware_image!(session, image_name)
          end
        end

      init_artifact =
        step("Rendering and uploading init-nerves to staging") do
          render_and_upload_init!(session, device, image_name)
        end

      step("Writing staging manifest") do
        write_staging_manifest!(session, module_artifacts, image_artifact, init_artifact)
      end

      step("Promoting staged artifacts") do
        promote_staging!(session)
      end

      if partial? do
        Mix.shell().info([
          :yellow,
          "\n  Partial deploy complete. ",
          device.init_path,
          " not swapped, sentinel not written.",
          :reset
        ])
      else
        step("Swapping #{device.init_path} (point of no return)") do
          swap_init_atomically!(session, device)
        end

        step("Writing install sentinel") do
          write_sentinel!(session, device, image_name, image_artifact && image_artifact.sha)
        end
      end
    after
      SSH.close(session)
    end

    final_message(host, partial?)
  end

  # -- Step implementations --

  defp precheck_already_installed!(session, device, reinstall?) do
    sentinel = "#{@onboard_mount}/#{@nerves_dir}/#{@sentinel_filename}"

    case SSH.run(session, "test -f '#{sentinel}' && cat '#{sentinel}' || echo '__missing__'") do
      {:ok, "__missing__"} ->
        Mix.shell().info("  No existing install sentinel — proceeding with fresh install")

      {:ok, contents} ->
        if reinstall? do
          Mix.shell().info("  Existing install detected (--reinstall set):\n#{indent(contents)}")
        else
          Mix.raise(
            "Nerves install sentinel already present at #{sentinel}:\n\n" <>
              indent(contents) <>
              "\n\nRe-run with --reinstall to redo the install on top.\n" <>
              "To restore stock: ssh root@<kobo> mv #{device.init_path}.stock #{device.init_path}"
          )
        end

      {:error, _} ->
        :ok
    end
  end

  defp backup_partition!(session, device, backup_dir) do
    root_partition = device.root_partition
    File.mkdir_p!(backup_dir)

    partition_name = root_partition |> String.split("/") |> List.last()
    timestamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d_%H%M%S")
    backup_file = Path.join(backup_dir, "#{partition_name}_#{timestamp}.img")

    Mix.shell().info("  Saving to: #{backup_file}")

    progress = fn bytes_so_far, total_bytes ->
      pct = div(bytes_so_far * 100, max(total_bytes, 1))

      IO.write(
        "\r  Downloading: #{format_size(bytes_so_far)} / #{format_size(total_bytes)} (#{pct}%)"
      )
    end

    SSH.stream_download!(session, root_partition, backup_file, on_progress: progress)
    IO.write("\n")

    actual_size = File.stat!(backup_file).size

    if actual_size == 0 do
      File.rm!(backup_file)
      Mix.raise("Partition backup failed — empty file received")
    end

    Mix.shell().info("  Computing local sha256...")
    local_sha = Checksum.local!(backup_file)

    Mix.shell().info("  Verifying against device sha256 of #{root_partition}...")
    remote_sha = Checksum.remote!(session, root_partition)

    if local_sha != remote_sha do
      File.rm!(backup_file)

      Mix.raise("""
      Partition backup sha256 mismatch — backup is unreliable.
        local:  #{local_sha}
        device: #{remote_sha}

      The Kobo's stock OS may have written to the filesystem during the backup.
      Reboot the device into a quiescent state (no apps open) and retry.
      """)
    end

    File.write!(backup_file <> ".sha256", "#{local_sha}  #{Path.basename(backup_file)}\n")

    Mix.shell().info(
      "  Backup verified: #{backup_file} (#{format_size(actual_size)}, sha256 #{short(local_sha)})"
    )
  end

  defp prepare_onboard!(session, device) do
    onboard_partition = device.onboard_partition
    kernel_version = device.kernel_version
    staging = staging_root()

    SSH.run!(
      session,
      "mountpoint -q #{@onboard_mount} || mount #{onboard_partition} #{@onboard_mount}"
    )

    SSH.run!(session, "rm -rf '#{staging}' && mkdir -p '#{staging}'")

    staging_module_dirs =
      device.kernel_modules
      |> Enum.map(fn {_name, rel_path} ->
        Path.dirname("#{staging}/modules/#{kernel_version}/#{rel_path}")
      end)
      |> Enum.uniq()

    final_module_dirs =
      device.kernel_modules
      |> Enum.map(fn {_name, rel_path} ->
        Path.dirname("#{@onboard_mount}/#{@nerves_dir}/modules/#{kernel_version}/#{rel_path}")
      end)
      |> Enum.uniq()

    SSH.run!(session, "mkdir -p #{Enum.join(staging_module_dirs ++ final_module_dirs, " ")}")

    Mix.shell().info("  Staging root: #{staging}")
  end

  defp upload_kernel_modules!(session, device) do
    kernel_version = device.kernel_version
    staging = staging_root()

    for {name, rel_path} <- device.kernel_modules do
      local_path = find_kernel_module(device, rel_path)
      staged_path = "#{staging}/modules/#{kernel_version}/#{rel_path}"
      final_path = "#{@onboard_mount}/#{@nerves_dir}/modules/#{kernel_version}/#{rel_path}"

      Mix.shell().info("  Uploading #{name}.ko -> staging")
      SSH.upload!(session, local_path, staged_path)

      local_sha = Checksum.local!(local_path)
      Checksum.verify_remote!(session, staged_path, local_sha)

      %{
        kind: :module,
        name: "#{name}.ko",
        staged: staged_path,
        final: final_path,
        sha: local_sha
      }
    end
  end

  defp find_kernel_module(device, rel_path) do
    kernel_version = device.kernel_version
    nerves_system_name = device.nerves_system

    nerves_system = System.get_env("NERVES_SYSTEM")

    search_paths =
      [
        nerves_system &&
          Path.join([nerves_system, "target", "lib", "modules", kernel_version, rel_path]),
        Path.expand(
          "~/.nerves/artifacts/#{nerves_system_name}-portable-*/target/lib/modules/#{kernel_version}/#{rel_path}"
        ),
        Path.expand(
          "../../../#{nerves_system_name}/.nerves/artifacts/#{nerves_system_name}-portable-*/target/lib/modules/#{kernel_version}/#{rel_path}"
        )
      ]
      |> Enum.reject(&is_nil/1)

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

  defp upload_firmware_image!(session, image_name) do
    staged_path = "#{staging_root()}/#{image_name}"
    final_path = "#{@onboard_mount}/#{@nerves_dir}/#{image_name}"
    local_size = File.stat!(image_name).size

    Mix.shell().info("  Uploading #{image_name} -> #{staged_path} via HTTP")
    SSH.stream_upload!(session, image_name, staged_path, timeout: 1_800_000)

    Mix.shell().info("  Computing sha256...")
    local_sha = Checksum.local!(image_name)

    Mix.shell().info("  Verifying device sha256...")
    Checksum.verify_remote!(session, staged_path, local_sha)

    Mix.shell().info("  Upload verified (#{format_size(local_size)}, sha256 #{short(local_sha)})")

    %{kind: :image, name: image_name, staged: staged_path, final: final_path, sha: local_sha}
  end

  defp render_and_upload_init!(session, device, image_name) do
    template = read_init_template!()

    image_path = "#{@nerves_dir}/#{image_name}"
    modules_dir = "#{@nerves_dir}/modules/#{device.kernel_version}"

    script =
      template
      |> String.replace("@@IMAGE_PATH@@", image_path)
      |> String.replace("@@MODULES_DIR@@", modules_dir)
      |> String.replace("@@ROOT_DEV@@", device.root_partition)
      |> String.replace("@@ONBOARD_DEV@@", device.onboard_partition)
      |> String.replace("@@PUSH_DEV@@", device.touch_device)

    staged_path = "#{staging_root()}/#{@init_staged_filename}"
    final_path = "#{@onboard_mount}/#{@nerves_dir}/#{@init_staged_filename}"

    tmp_path = Path.join(System.tmp_dir!(), "init-nerves-#{System.unique_integer([:positive])}")

    try do
      File.write!(tmp_path, script)
      local_sha = Checksum.local!(tmp_path)

      Mix.shell().info("  Uploading init-nerves -> #{staged_path}")
      SSH.upload!(session, tmp_path, staged_path)
      Checksum.verify_remote!(session, staged_path, local_sha)

      Mix.shell().info("  Image path baked into init script: #{image_path}")

      %{
        kind: :init,
        name: @init_staged_filename,
        staged: staged_path,
        final: final_path,
        sha: local_sha
      }
    after
      File.rm(tmp_path)
    end
  end

  defp read_init_template! do
    template_path = Application.app_dir(:kobo_firmware, "priv/init-nerves")

    if File.exists?(template_path) do
      File.read!(template_path)
    else
      fallback = Path.expand("../../../../priv/init-nerves", __DIR__)

      unless File.exists?(fallback) do
        Mix.raise("init-nerves template not found at #{template_path} or #{fallback}")
      end

      File.read!(fallback)
    end
  end

  defp write_staging_manifest!(session, module_artifacts, image_artifact, init_artifact) do
    artifacts = Enum.reject(module_artifacts ++ [image_artifact, init_artifact], &is_nil/1)
    staging = staging_root()

    body =
      Enum.map_join(artifacts, "\n", fn %{staged: staged, sha: sha} ->
        rel = String.replace_prefix(staged, "#{staging}/", "")
        "#{sha}  #{rel}"
      end) <> "\n"

    manifest_path = "#{staging}/checksums.txt"
    upload_string!(session, body, manifest_path)

    Mix.shell().info("  Wrote #{manifest_path} (#{length(artifacts)} artifacts)")
  end

  defp promote_staging!(session) do
    staging = staging_root()
    nerves_root = "#{@onboard_mount}/#{@nerves_dir}"

    # Per-file rename within /mnt/onboard (FAT32) is atomic. Idempotent: re-run
    # after a partial failure picks up where it left off (find won't re-list
    # files that have already been moved).
    script = """
    set -e
    cd '#{staging}'
    find . -type f ! -name 'checksums.txt' | while IFS= read -r f; do
      target="#{nerves_root}/$f"
      mkdir -p "$(dirname "$target")"
      mv -f "$f" "$target"
    done
    mv -f checksums.txt '#{nerves_root}/checksums.txt' 2>/dev/null || true
    cd '#{nerves_root}'
    find '#{staging}' -depth -type d -empty -delete 2>/dev/null || true
    rmdir '#{staging}' 2>/dev/null || true
    """

    run_remote_script!(session, script)
    Mix.shell().info("  Staging contents promoted to #{nerves_root}/")
  end

  defp swap_init_atomically!(session, device) do
    init_path = device.init_path
    init_stock = "#{init_path}.stock"
    init_new = "#{init_path}.new"
    init_source = "#{@onboard_mount}/#{@nerves_dir}/#{@init_staged_filename}"

    script = """
    set -e
    if [ ! -f '#{init_stock}' ]; then
      cp -p '#{init_path}' '#{init_stock}'
    fi
    cp '#{init_source}' '#{init_new}'
    chmod 755 '#{init_new}'
    sync
    mv '#{init_new}' '#{init_path}'
    sync
    """

    try do
      run_remote_script!(session, script)
      Mix.shell().info("  #{init_path} swapped (stock preserved at #{init_stock})")
    rescue
      e ->
        Mix.shell().error([
          :red,
          "\n  CRITICAL: init swap failed mid-flight.\n",
          "  Stock init may still be at #{init_stock}.\n",
          "  Recover with: ssh root@<kobo> mv #{init_stock} #{init_path}\n",
          :reset
        ])

        reraise e, __STACKTRACE__
    end
  end

  defp write_sentinel!(session, device, image_name, image_sha) do
    sentinel_path = "#{@onboard_mount}/#{@nerves_dir}/#{@sentinel_filename}"

    image_sha =
      image_sha || Checksum.remote!(session, "#{@onboard_mount}/#{@nerves_dir}/#{image_name}")

    body =
      sentinel_json(%{
        installed_at: DateTime.utc_now() |> DateTime.to_iso8601(),
        image: "#{@nerves_dir}/#{image_name}",
        image_sha256: image_sha,
        kernel_version: device.kernel_version,
        codename: device.codename,
        kobo_firmware_version: project_version()
      }) <> "\n"

    upload_string!(session, body, sentinel_path)
    Mix.shell().info("  Wrote #{sentinel_path}")
  end

  defp upload_string!(session, body, remote_path) do
    tmp = Path.join(System.tmp_dir!(), "kobo-upload-#{System.unique_integer([:positive])}")

    try do
      File.write!(tmp, body)
      SSH.upload!(session, tmp, remote_path)
    after
      File.rm(tmp)
    end
  end

  # Multi-line scripts are unreliable when sent inline through the PTY (input
  # echo, secondary prompts, partial line buffering). Upload as a tempfile and
  # exec — single command, deterministic.
  defp run_remote_script!(session, script) do
    remote_script = "/tmp/kobo-install-#{System.unique_integer([:positive])}.sh"
    upload_string!(session, script, remote_script)

    try do
      SSH.run!(session, "sh '#{remote_script}'")
    after
      SSH.run(session, "rm -f '#{remote_script}'")
    end
  end

  defp sentinel_json(map) do
    fields =
      map
      |> Enum.sort_by(fn {k, _} -> Atom.to_string(k) end)
      |> Enum.map_join(",\n", fn {k, v} ->
        ~s(  "#{k}": "#{escape_json_string(to_string(v))}")
      end)

    "{\n#{fields}\n}"
  end

  defp escape_json_string(s) do
    s
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
    |> String.replace("\n", "\\n")
    |> String.replace("\r", "\\r")
    |> String.replace("\t", "\\t")
  end

  defp project_version do
    Mix.Project.config()[:version] || "unknown"
  end

  # -- Helpers --

  defp staging_root, do: "#{@onboard_mount}/#{@nerves_dir}/#{@staging_subdir}"

  defp step(message, do: block) do
    Mix.shell().info(["\n", :cyan, "==> ", :reset, message])
    block
  end

  defp indent(text) do
    text
    |> String.split("\n")
    |> Enum.map_join("\n", &("    " <> &1))
  end

  defp short(hex), do: String.slice(hex, 0, 12) <> "..."

  defp format_size(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_size(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"

  defp format_size(bytes) when bytes < 1024 * 1024 * 1024,
    do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"

  defp format_size(bytes), do: "#{Float.round(bytes / (1024 * 1024 * 1024), 2)} GB"

  defp final_message(_host, true) do
    Mix.shell().info([
      "\n",
      :yellow,
      "Partial deploy complete.",
      :reset,
      "\n\n",
      "Skipped artifacts were not staged or promoted; init was not swapped.\n",
      "Re-run without --skip-modules / --skip-firmware for a full install.\n"
    ])
  end

  defp final_message(host, false) do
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
end
