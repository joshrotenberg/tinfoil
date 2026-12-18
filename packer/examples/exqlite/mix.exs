defmodule ExqliteDemo.MixProject do
  use Mix.Project

  def project do
    [
      app: :exqlite_demo,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [{:exqlite, "== 0.43.0"}],
      releases: [exqlite_demo: [include_erts: true, include_executables_for: [:unix]]]
    ]
  end
end
