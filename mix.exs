defmodule Alchemsh.MixProject do
  use Mix.Project

  def project do
    [
      app: :alchemsh,
      version: "0.2.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: [],
      escript: [
        main_module: Alchemsh.CLI,
        name: "alchemsh",
        path: "priv/alchemsh.escript",
        emu_args: "+sbwt none +sbwtdcpu none +sbwtdio none"
      ],
      description: "An Elixir-powered Unix shell"
    ]
  end

  def application do
    [
      extra_applications: [:iex, :logger, :crypto]
    ]
  end
end
