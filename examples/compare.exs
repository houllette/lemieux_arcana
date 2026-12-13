# Run only against the disposable local database described in the README.
defmodule HandbookComparison do
  @moduledoc false

  alias Lemieux.Extensions.Knowledge
  alias LemieuxArcana.CLI
  alias LemieuxArcana.CLI.Repo

  @sources [
    {"delivery",
     "When a webhook delivery fails, use exponential retry backoff with jitter. Stop after seven attempts.",
     "retry backoff", "what delay follows a failed callback"},
    {"backups",
     "The database backup schedule runs nightly at midnight UTC. Keep a month of snapshots.",
     "backup schedule", "how long do we retain copies of the data"},
    {"mail", "The support mailbox is staffed from Monday through Friday during business hours.",
     "support mailbox", "when do people answer customer emails"},
    {"billing", "We invoice customers in Canadian dollars and accept electronic payment.",
     "invoice customers", "which currency for my bill"},
    {"access",
     "New engineers request repository access from a team lead. Read rights expire after one year.",
     "repository access", "who can grant me permission to view code"},
    {"release",
     "Publish new release archives on Tuesdays after two reviewers approve the changes.",
     "release archives", "how many approvals before shipping"}
  ]

  @controls [
    "best fruit for a pie",
    "directions to the airport",
    "what is the weather",
    "explain recursion",
    "gardening equipment",
    "who drew the logo"
  ]

  # Same subject, different fact. Finding a related passage does not
  # establish that it contains the requested answer.
  @near_misses [
    "Which HTTP response codes can a webhook retry?",
    "Where is the backup encryption key?",
    "What is the customer support phone number?",
    "What is the late payment penalty?",
    "Can contractors grant administrative access?",
    "Which teams approve emergency releases?"
  ]

  @spec run() :: :ok
  def run do
    env = System.get_env()
    {:ok, config} = CLI.config(["setup"], env)

    unless URI.parse(config.repo[:url]).path in [
             "/lemieux_arcana_eval",
             "/lemieux_arcana_eval_minilm"
           ],
           do: raise("This example requires a disposable lemieux_arcana_eval database")

    Application.put_env(:arcana, :embedder, config.embedder)
    {:ok, repo} = Repo.start_link(config.repo)
    collection = "evaluation-" <> Ecto.UUID.generate()

    try do
      cases =
        for {name, text, literal, paraphrase} <- @sources do
          id = insert(collection, name, text)
          insert("foreign-" <> collection, name, "Out of scope. " <> text)
          [{literal, id}, {paraphrase, id}]
        end

      questions = List.flatten(cases) ++ Enum.map(@controls, &{&1, nil})

      for mode <- [:keyword, :vector, :hybrid] do
        options = [
          repo: Repo,
          collections: [collection],
          authorize: fn _ -> :allow end,
          epoch: "v1",
          mode: mode,
          timeout_ms: 10_000
        ]

        options =
          if config.threshold,
            do: Keyword.put(options, :threshold, config.threshold),
            else: options

        {:ok, state} = LemieuxArcana.init(options)
        [search, fetch] = Knowledge.tools(state)
        observations = Enum.map(questions, &measure(&1, search, fetch))
        near = Enum.map(@near_misses, &measure({&1, nil}, search, fetch))
        latencies = observations |> Enum.map(& &1.us) |> Enum.sort()

        report = %{
          mode: mode,
          model: env["LEMIEUX_ARCANA_MODEL"],
          threshold: LemieuxArcana.describe(state)["threshold"],
          answerable: length(@sources) * 2,
          controls: length(@controls),
          top_one: Enum.count(observations, & &1.first),
          hits_at_three: Enum.count(observations, & &1.found),
          false_matches: Enum.count(observations, & &1.false_match),
          near_misses: length(near),
          near_miss_matches: Enum.count(near, & &1.false_match),
          median_search_us: Enum.at(latencies, div(length(latencies) - 1, 2))
        }

        IO.puts(JSON.encode!(report))
      end

      :ok
    after
      Supervisor.stop(repo)
    end
  end

  defp insert(collection, source_id, text) do
    {:ok, doc} =
      Arcana.ingest(text,
        repo: Repo,
        collection: collection,
        source_id: source_id,
        graph: false,
        on_chunk_error: :abort
      )

    doc.id
  end

  defp measure({query, expected}, search, fetch) do
    {us, {:ok, %{"matches" => rows}}} =
      :timer.tc(fn ->
        Knowledge.call(search, %{"query" => query}, %{})
      end)

    for row <- rows do
      {:ok, %{"passage" => current}} =
        Knowledge.call(fetch, Map.take(row, ["key", "revision"]), %{})

      true = current["revision"] == row["revision"]
      false = String.contains?(current["excerpt"], "Out of scope.")
    end

    ids = Enum.map(rows, & &1["document_id"])

    %{
      us: us,
      first: expected != nil and List.first(ids) == expected,
      found: expected in ids,
      false_match: is_nil(expected) and rows != []
    }
  end
end

HandbookComparison.run()
