defmodule MixService.MixProject do
  use Mix.Project

  def project do
    [
      app: :mix_service,
      version: "0.1.0",
      releases: [mix_service: [include_executables_for: [:unix]]]
    ]
  end

  def application, do: [mod: {MixService, []}]
end
