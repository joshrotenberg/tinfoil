defmodule Demo.MixProject do
  use Mix.Project

  def project do
    [
      app: :demo,
      version: "0.1.0",
      elixir: "~> 1.20",
      releases: [demo: [include_erts: true, include_executables_for: [:unix]]]
    ]
  end
end
