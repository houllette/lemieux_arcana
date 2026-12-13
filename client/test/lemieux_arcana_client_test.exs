defmodule LemieuxArcanaClientTest do
  use ExUnit.Case, async: true

  test "installing the client carries no database drivers and never consents to search" do
    refute Map.has_key?(Mix.Project.deps_paths(), :ecto_sql)
    refute Map.has_key?(Mix.Project.deps_paths(), :arcana)
    assert {:error, _} = LemieuxArcanaClient.init(config: %{})
    assert {:error, _} = LemieuxArcanaClient.init(config: %{"server" => "wiki", "epoch" => "one"})
  end

  test "activation requires the host retrieval API" do
    grant = [config: %{"server" => "handbook", "automatic" => true, "epoch" => "one"}]

    if Code.ensure_loaded?(Lemieux.Extensions.Retrieval) do
      assert {:ok, %{server: "handbook"}} = LemieuxArcanaClient.init(grant)
    else
      assert {:error, message} = LemieuxArcanaClient.init(grant)
      assert message =~ "knowledge retrieval"
    end
  end
end
