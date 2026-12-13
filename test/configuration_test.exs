defmodule LemieuxArcana.ConfigurationTest do
  use ExUnit.Case, async: false
  alias Lemieux.Extensions.Knowledge
  alias LemieuxArcana.{TestEncoder, TestRepo}

  @moduletag :postgres

  setup do
    saved =
      for key <- [:embedder, :search, :reranker], do: {key, Application.fetch_env(:arcana, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:arcana, key, v)
          :error -> Application.delete_env(:arcana, key)
        end
      end
    end)

    name = Ecto.UUID.generate()
    {:ok, _} = Arcana.ingest("Queue retry jitter", repo: TestRepo, collection: name, graph: false)
    %{opts: [repo: TestRepo, collections: [name], epoch: "1", authorize: fn _ -> :allow end]}
  end

  test "ambient rewriting, reranking, graph and vector settings cannot start inference in keyword mode",
       c do
    parent = self()

    rewrite = fn _ ->
      send(parent, :rewritten)
      "other"
    end

    rank = fn _, _, _ ->
      send(parent, :reranked)
      {:ok, []}
    end

    Application.put_env(:arcana, :embedder, {TestEncoder, notify: parent})
    Application.put_env(:arcana, :reranker, rank)

    Application.put_env(:arcana, :search,
      mode: :hybrid,
      collection: :all,
      rewriter: rewrite,
      graph: true
    )

    {:ok, config} = LemieuxArcana.init(c.opts)
    [tool, _] = Knowledge.tools(config)
    assert {:ok, %{"matches" => [_]}} = Knowledge.call(tool, %{"query" => "retry"}, %{})
    refute_receive :rewritten, 30
    refute_receive :reranked, 30
    refute_receive {:embedded, _, _}, 30
  end

  test "an ambient source restriction is never relaxed by keyword fallback", c do
    Application.put_env(:arcana, :search, source_id: "different-source")
    {:ok, config} = LemieuxArcana.init(c.opts)
    [tool, _] = Knowledge.tools(config)
    query = %{"query" => "What is the queue retry jitter policy?"}
    assert {:ok, %{"matches" => []}} = Knowledge.call(tool, query, %{})
  end

  test "a host changing the configured encoder requires a fresh grant", c do
    {:ok, config} = LemieuxArcana.init([mode: :hybrid] ++ c.opts)
    [tool, _] = Knowledge.tools(config)
    Application.put_env(:arcana, :embedder, {TestEncoder, notify: self()})
    assert {:error, :unavailable} = Knowledge.call(tool, %{"query" => "retry"}, %{})
    refute_receive {:embedded, _, _}, 30
  end
end
