defmodule LemieuxArcana.CLITest do
  use ExUnit.Case, async: true

  alias LemieuxArcana.CLI

  @env %{
    "LEMIEUX_ARCANA_DATABASE_URL" => "postgres://localhost/knowledge",
    "LEMIEUX_ARCANA_COLLECTION" => "handbook"
  }
  @moduletag :tmp_dir

  test "serve and search default to keyword and use a read-only connection" do
    for args <- [["serve"], ["search", "test"]] do
      assert {:ok, config} = CLI.config(args, @env)
      assert config.mode == :keyword
      assert config.embedder == nil
      assert config.repo[:parameters][:default_transaction_read_only] == "on"
    end

    assert {:error, _} = CLI.config(["serve"], %{})
    assert {:error, _} = CLI.config(["ingest", "docs", "doc.md"], @env)
    assert {:error, _} = CLI.config(["serve"], Map.put(@env, "LEMIEUX_ARCANA_MODE", "vector"))
    assert {:error, _} = CLI.config(["serve"], Map.put(@env, "LEMIEUX_ARCANA_MODE", "ask"))

    assert {:error, _} =
             CLI.config(
               ["serve"],
               Map.put(@env, "LEMIEUX_ARCANA_DATABASE_URL", "postgres://external.invalid/test")
             )

    assert {:error, _} = CLI.config(["serve", "ingest"], @env)
  end

  test "the local reader can require all keyword terms" do
    assert {:ok, %{keyword_fallback: true}} = CLI.config(["serve"], @env)
    off = Map.put(@env, "LEMIEUX_ARCANA_KEYWORD_FALLBACK", "off")
    assert {:ok, %{keyword_fallback: false}} = CLI.config(["serve"], off)

    assert {:error, _} =
             CLI.config(["serve"], Map.put(off, "LEMIEUX_ARCANA_KEYWORD_FALLBACK", "typo"))
  end

  test "an optional threshold is bounded and parsed explicitly" do
    assert {:ok, %{threshold: 0.52}} =
             CLI.config(["serve"], Map.put(@env, "LEMIEUX_ARCANA_THRESHOLD", "0.52"))

    for bad <- ["", "NaN", "1.01", "-0.1", "20%"] do
      assert {:error, _} = CLI.config(["serve"], Map.put(@env, "LEMIEUX_ARCANA_THRESHOLD", bad))
    end
  end

  test "ingestion and hybrid search require an explicit local model" do
    for {model, dimension} <- [{"all-minilm:22m", 384}, {"nomic-embed-text:v1.5", 768}] do
      env = Map.merge(@env, %{"LEMIEUX_ARCANA_MODEL" => model, "LEMIEUX_ARCANA_MODE" => "hybrid"})

      for args <- [["setup"], ["ingest", "docs", "doc.md"], ["serve"]] do
        assert {:ok, config} = CLI.config(args, env)
        assert Arcana.Embedder.dimensions(config.embedder) == dimension
        assert !!config.repo[:parameters][:default_transaction_read_only] == (args == ["serve"])
      end
    end

    for model <- ["fake", "cloud:model", ""] do
      assert {:error, _} = CLI.config(["setup"], Map.put(@env, "LEMIEUX_ARCANA_MODEL", model))
    end
  end

  test "ingestion accepts one bounded UTF-8 text file and refuses symlinks", c do
    file = Path.join(c.tmp_dir, "team.md")
    link = Path.join(c.tmp_dir, "link.txt")
    File.write!(file, "Hello!")
    File.ln_s!(file, link)
    assert {:ok, "Hello!"} = CLI.read_document(file)
    assert {:error, _} = CLI.read_document(link)

    for bad <- [" ", <<255>>, "binary\0data", String.duplicate("x", 1_048_577)] do
      File.write!(file, bad)
      assert {:error, _} = CLI.read_document(file)
    end
  end
end
