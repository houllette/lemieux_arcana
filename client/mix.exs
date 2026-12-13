defmodule LemieuxArcanaClient.MixProject do
  use Mix.Project

  def project do
    [
      app: :lemieux_arcana_client,
      version: "0.1.0",
      elixir: "~> 1.19",
      description: "Automatic, cited retrieval from a personal Arcana MCP server in Lemieux",
      package: [
        licenses: ["Apache-2.0"],
        links: %{"GitHub" => "https://github.com/houllette/lemieux_arcana/tree/main/client"},
        files: ~w(lib mix.exs README.md LICENSE NOTICE lmx)
      ],
      lmx: [requires: ["knowledge", "mcp"]],
      aliases: [bundle: ["compile", &bundle/1]],
      deps: [lemieux()]
    ]
  end

  # Lemieux 1.4 supports local bundles. The package-aware builder also
  # records the runtime requirements. Keep the 1.4 path only for projects
  # whose sole runtime dependency is Lemieux.
  defp bundle(_) do
    if match?({:ok, _}, Mix.Tasks.Lmx.Extension.Build.options(["--package"])) do
      Mix.Task.run("lmx.extension.build", ["--package"])
    else
      config = project()
      [{:lemieux, range}] = config[:deps]
      output = Path.join("lmx", "otp-#{System.otp_release()}")
      Mix.Task.run("lmx.extension.build", ["--output", output])
      file = Path.join(output, "extension.json")
      manifest = JSON.decode!(File.read!(file))

      package = %{
        "name" => Atom.to_string(config[:app]),
        "version" => config[:version],
        "lemieux" => range,
        "capabilities" => config[:lmx][:requires],
        "requires" => %{}
      }

      # The Docs chunk also records the absolute source path. Strip only the staged copy.
      ebin = Path.join(output, hd(manifest["ebin"]))

      for file <- File.ls!(ebin), String.ends_with?(file, ".beam") do
        path = Path.join(ebin, file)
        {:ok, _, chunks} = :beam_lib.all_chunks(String.to_charlist(path))
        kept = Enum.reject(chunks, &(elem(&1, 0) in [~c"CInf", ~c"Dbgi", ~c"Docs"]))
        {:ok, bytes} = :beam_lib.build_module(kept)
        File.write!(path, bytes)
      end

      File.write!(file, JSON.encode!(Map.put(manifest, "package", package)))
    end
  end

  # The Lemieux compatibility job checks this pinned repository against
  # the candidate host. A production build always uses the published spec.
  defp lemieux do
    case {Mix.env(), System.get_env("LEMIEUX_EXTENSION_BASE")} do
      {:test, path} when is_binary(path) -> {:lemieux, path: path}
      _ -> {:lemieux, "~> 1.4"}
    end
  end
end
