defmodule LemieuxArcana.MixProject do
  use Mix.Project

  def project do
    [
      app: :lemieux_arcana,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      description: "Cited, scoped Arcana retrieval for Lemieux agents",
      package: [
        licenses: ["Apache-2.0"],
        links: %{"GitHub" => "https://github.com/houllette/lemieux_arcana"}
      ],
      elixirc_paths:
        if(Mix.env() == :test, do: ["lib", "test/support", "client/lib"], else: ["lib"]),
      deps: [
        {:lemieux, github: "houllette/lemieux", ref: "8ec304f9fb77a15f38196ccab044768e859d05d2"},
        {:arcana, "~> 4.0.3"},
        {:ecto_sql, "~> 3.12"},
        {:postgrex, "~> 0.19"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
