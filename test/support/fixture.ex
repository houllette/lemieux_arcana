defmodule LemieuxArcana.TestRepo do
  use Ecto.Repo, otp_app: :lemieux_arcana, adapter: Ecto.Adapters.Postgres
end

defmodule LemieuxArcana.TestMigration do
  use Ecto.Migration
  def up, do: Arcana.Migration.up(dimensions: 384)
  def down, do: Arcana.Migration.down()
end

defmodule LemieuxArcana.TestGraphMigration do
  use Ecto.Migration
  def up, do: Arcana.Graph.Migration.up(dimensions: 384)
  def down, do: Arcana.Graph.Migration.down()
end

defmodule LemieuxArcana.TestEncoder do
  @behaviour Arcana.Embedder

  @impl true
  def dimensions(_), do: 384

  @impl true
  def embed(text, opts) do
    if pid = opts[:notify], do: send(pid, {:embedded, opts[:intent], text})

    axis =
      cond do
        String.contains?(text, ["retry", "attempts", "jitter"]) -> 0
        String.contains?(text, ["garden", "tree"]) -> 1
        true -> 2
      end

    {:ok, List.replace_at(List.duplicate(0.0, 384), axis, 1.0)}
  end
end
