defmodule RustlerDemo.MixProject do
  use Mix.Project

  def project do
    [
      app: :rustler_demo,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [{:rustler, "== 0.38.0", runtime: false}],
      releases: [rustler_demo: [include_erts: true, include_executables_for: [:unix]]]
    ]
  end
end
