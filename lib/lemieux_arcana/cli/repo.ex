defmodule LemieuxArcana.CLI.Repo do
  @moduledoc false
  use Ecto.Repo, otp_app: :lemieux_arcana, adapter: Ecto.Adapters.Postgres
end

defmodule LemieuxArcana.CLI.Install do
  @moduledoc false
  use Ecto.Migration
  def up, do: Arcana.Migration.up(dimensions: Arcana.Embedder.dimensions(Arcana.embedder()))
end
