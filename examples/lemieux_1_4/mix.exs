defmodule Handbook.MixProject do
  use Mix.Project

  def project do
    [
      app: :handbook,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: [{:lemieux, "== 1.4.0"}]
    ]
  end
end
