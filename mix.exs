defmodule KoboFirmware.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/Spin42/kobo_firmware"

  def project do
    [
      app: :kobo_firmware,
      version: @version,
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      docs: docs(),
      description: description(),
      package: package()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :ssh]
    ]
  end

  defp deps do
    [
      {:ex_doc, "~> 0.31", only: :dev, runtime: false}
    ]
  end

  defp docs do
    [
      main: "KoboFirmware",
      source_url: @source_url
    ]
  end

  defp description do
    "Mix task for preparing Kobo e-readers to run Nerves firmware. " <>
      "Connects over SSH, backs up partitions, extracts firmware blobs, " <>
      "builds Nerves images, and deploys them to the device."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end
end
