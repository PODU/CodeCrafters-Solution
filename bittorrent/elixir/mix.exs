defmodule App.MixProject do
  use Mix.Project

  def project do
    [
      app: :codecrafters_bittorrent,
      version: "1.0.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      escript: [main_module: Main]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  # :crypto does SHA-1 and :inets has the HTTP client (:httpc) for the tracker.
  def application do
    [
      extra_applications: [:logger, :crypto, :inets]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    []
  end
end
