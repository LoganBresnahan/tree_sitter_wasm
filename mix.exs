defmodule TreeSitterWasm.MixProject do
  use Mix.Project

  # ARCH-1 tree-sitter highlighter NIF (ADR-0021 §7 / ADR-0023 point 8).
  # Standalone, extractable: geex consumes it as a path/github dep during the
  # spike; publish to hex once the highlight/3 API stabilizes.
  def project do
    [
      app: :tree_sitter_wasm,
      version: "0.0.0",
      elixir: "~> 1.17",
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [{:rustler, "~> 0.38"}]
  end
end
