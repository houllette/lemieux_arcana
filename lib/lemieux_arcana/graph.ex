defmodule LemieuxArcana.Graph do
  @moduledoc false
  import Ecto.Query
  alias Arcana.{Chunk, Collection, Document}
  alias Arcana.Graph.{Entity, EntityMention, Relationship, RelationshipEvidence}

  # These optional paths resolve exact entity names to published source
  # chunks. A graph label or summary cannot itself serve as evidence.
  # Scope the endpoint(s) AND the document, even for inconsistent links.
  @spec ids(state :: struct(), query :: String.t(), limit :: pos_integer()) :: [String.t()]
  def ids(%{graph: false}, _, _), do: []

  def ids(state, query, limit) do
    name = String.trim(query)

    mentions =
      state.repo.all(
        from(m in EntityMention,
          join: e in Entity,
          on: e.id == m.entity_id,
          join: c in Chunk,
          on: c.id == m.chunk_id,
          join: d in Document,
          on: d.id == c.document_id and d.collection_id == e.collection_id,
          join: a in Collection,
          on: a.id == d.collection_id,
          where:
            a.name in ^state.collections and d.status == :completed and
              fragment("lower(?) = lower(?)", e.name, ^name),
          distinct: true,
          order_by: c.id,
          select: c.id,
          limit: ^limit
        )
      )

    if state.graph == :relationships and length(mentions) < limit,
      do: mentions ++ relationships(state, name, limit),
      else: mentions
  end

  # Only the chunk supporting this edge qualifies. Traversing to all
  # documents about the neighbor would invite unrelated passages.
  defp relationships(state, name, limit) do
    state.repo.all(
      from(ev in RelationshipEvidence,
        join: r in Relationship,
        on: r.id == ev.relationship_id,
        join: s in Entity,
        on: s.id == r.source_id,
        join: t in Entity,
        on: t.id == r.target_id and t.collection_id == s.collection_id,
        join: c in Chunk,
        on: c.id == ev.chunk_id,
        join: d in Document,
        on: d.id == c.document_id and d.collection_id == s.collection_id,
        join: a in Collection,
        on: a.id == d.collection_id,
        where:
          a.name in ^state.collections and d.status == :completed and
            (fragment("lower(?) = lower(?)", s.name, ^name) or
               fragment("lower(?) = lower(?)", t.name, ^name)),
        distinct: true,
        order_by: c.id,
        select: c.id,
        limit: ^limit
      )
    )
  end
end
