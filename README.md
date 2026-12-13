# Lemieux Arcana

Search a handbook, incident archive or API reference from [Lemieux](https://github.com/houllette/lemieux).
[Arcana](https://github.com/georgeguimaraes/arcana) indexes the documents in
PostgreSQL with pgvector. Lemieux runs the agent and chooses when to consult
the collection. Each result includes a document ID, a location and a revision
that the agent can use to fetch the passage again.

- **Using [lmx 1.4.0](https://github.com/houllette/lemieux/releases/tag/v1.4.0)?**
  [Run the stdio server](#try-it-with-lmx) with your existing terminal app.
- **Using [Lemieux 1.4.0 from Hex](https://hex.pm/packages/lemieux/1.4.0)?**
  [Pass the server to your application](#use-the-released-lemieux-140-library).
  No dependency changes are needed in the client.
- **Want automatic lookup in a package-aware lmx?** [Install the small client](client/README.md)
  and grant it access to your personal server. Your terminal app stays free
  of database drivers.
- **Embedding Lemieux?** [Mount the extension](#embed-in-an-elixir-application)
  in a harness built with the newer knowledge API.
- **Remembering a user preference?** Use Lemieux's built-in agent memory.
  A handbook passage is reference material. It never becomes a standing
  decision automatically.

This extension is a source preview. Its server and in-process adapter use
the [merged Lemieux commit](https://github.com/houllette/lemieux/commit/8ec304f9fb77a15f38196ccab044768e859d05d2)
that supplies `Lemieux.Extensions.Knowledge`. The released 1.4.0 clients
use their built-in MCP support to call that server. The automatic client
and the in-process adapter need the newer knowledge API.

## Try it with lmx

Build from the repository root with the Elixir and Erlang versions in
[.tool-versions](.tool-versions). You need PostgreSQL with pgvector and a trusted
local Ollama server for indexing. The default keyword reader works with the
embedding server stopped. The following example uses only synthetic text.

```sh
git clone https://github.com/houllette/lemieux_arcana.git
cd lemieux_arcana
mix deps.get --check-locked
MIX_ENV=prod mix release
export HANDBOOK_BIN="$PWD/_build/prod/rel/lemieux_arcana/bin/lemieux-arcana"
"$HANDBOOK_BIN" --help
```

Use a fresh database. For a disposable local demo with Docker, run these
commands in one shell. The container deletes its data when stopped. Keep a
persistent installation on a backed-up volume.

```sh
owner=$(openssl rand -hex 20)
reader=$(openssl rand -hex 20)
docker run --rm -d --name arcana-demo -p 127.0.0.1:55432:5432 \
  -e POSTGRES_PASSWORD="$owner" -e POSTGRES_DB=handbook pgvector/pgvector:pg17
until docker exec arcana-demo pg_isready -U postgres -d handbook -h 127.0.0.1; do sleep 1; done
export LEMIEUX_ARCANA_DATABASE_URL="postgres://postgres:$owner@127.0.0.1:55432/handbook"
export LEMIEUX_ARCANA_COLLECTION=handbook
export LEMIEUX_ARCANA_MODEL=nomic-embed-text:v1.5
```

With the local Ollama service running, install the model once. The first pull
downloads model weights. The extension never starts a server or pulls a model.

```sh
ollama pull "$LEMIEUX_ARCANA_MODEL"
"$HANDBOOK_BIN" setup
demo=$(mktemp -d)
printf '%s\n' 'Retry webhook deliveries with exponential backoff and jitter. Stop after seven attempts.' > "$demo/retries.md"
"$HANDBOOK_BIN" ingest retries.md "$demo/retries.md"
"$HANDBOOK_BIN" search retry backoff
LEMIEUX_ARCANA_MODE=hybrid "$HANDBOOK_BIN" search "what delay follows a failed callback"
```

`setup` applies the Arcana schema and verifies vector dimensions. `ingest`
accepts a public source ID and one regular UTF-8 `.md` or `.txt` file up to
1 MiB. Running it again for the same ID replaces that document in the same
collection. Keep paths and private identifiers out of the source ID because it
appears in citations. Each document is split into overlapping chunks before
embedding. Set the same model for setup, ingestion and semantic reads.

### Give the reader its own credentials

`search` and `serve` request read-only database sessions. Give the reader
only SELECT privileges in a database containing material this principal can
read. Table grants cover all rows. For stronger separation use distinct
databases or host-managed database policies for each trust boundary.

```sh
docker exec -i arcana-demo psql -v ON_ERROR_STOP=1 -U postgres -d handbook <<SQL
CREATE ROLE handbook_reader LOGIN PASSWORD '$reader';
GRANT USAGE ON SCHEMA public TO handbook_reader;
GRANT SELECT ON arcana_collections, arcana_documents, arcana_chunks TO handbook_reader;
SQL
export HANDBOOK_SECRET="postgres://handbook_reader:$reader@127.0.0.1:55432/handbook"
unset LEMIEUX_ARCANA_DATABASE_URL owner reader
```

Copy the output of `echo "$HANDBOOK_BIN"` into `command` below. Save this
file as `handbook.json` in a trusted directory outside the workspace. Leave
the environment reference literal. Supply the reader URL from the launching
shell or your secret manager.

```json
{
  "mcpServers": {
    "handbook": {
      "command": "/absolute/path/to/bin/lemieux-arcana",
      "args": ["serve"],
      "env": {
        "LEMIEUX_ARCANA_DATABASE_URL": "${HANDBOOK_SECRET}",
        "LEMIEUX_ARCANA_COLLECTION": "handbook",
        "LEMIEUX_ARCANA_MODE": "keyword"
      }
    }
  }
}
```

Start `lmx --mcp-config /absolute/path/to/handbook.json` and check `/mcp`.
Try asking *Search the handbook for retry backoff. Fetch the passage, cite
its source and tell me how many attempts are allowed. If the passage doesn't
specify an answer, say so.* Your configured answering model will see the
tool results. Its normal usage charges and provider policies apply.

To combine local decisions with a handbook in 1.4.0, pass
`--agent-memory project --memory-access read-only --require-recall-key delivery.policy`
alongside `--mcp-config`. Use an existing approved key from
`lmx agent-memory list`. A missing required decision blocks the request.
Fetching a passage leaves that project decision unchanged.

The server offers only `knowledge_search` and `knowledge_fetch`. In a
headless run, grant just `mcp__handbook__knowledge_search` and
`mcp__handbook__knowledge_fetch` using a trusted personal permissions file.
Keep that server name bound to the intended executable. The same grant
applies to everyone using one stdio pipe. Use a separate process per grant.
Each connection accepts newline-delimited JSON-RPC with a 64 KiB frame
limit, up to four concurrent calls and cancellation. There is no HTTP listener.

| Variable | Standalone behavior |
| --- | --- |
| `LEMIEUX_ARCANA_DATABASE_URL` | Required loopback PostgreSQL URL without query parameters. |
| `LEMIEUX_ARCANA_COLLECTION` | One required collection name, up to 128 bytes. |
| `LEMIEUX_ARCANA_MODEL` | `nomic-embed-text:v1.5` (768) or `all-minilm:22m` (384). Omit for keyword reads. |
| `LEMIEUX_ARCANA_PORT` | Local embedding server on `127.0.0.1`, default `11434`. |
| `LEMIEUX_ARCANA_MODE` | `keyword` by default. To enable `vector` or `hybrid` in lmx, set this and the matching model in the MCP server's `env`. |
| `LEMIEUX_ARCANA_THRESHOLD` | Optional minimum score from 0 to 1. Calibrate per mode and corpus. |
| `LEMIEUX_ARCANA_KEYWORD_FALLBACK` | `on` by default. Use `off` to require every keyword. |

Switching models or preprocessing requires a fresh index, even for two
models of the same width. Keep model revisions stable. The dimension check
can only detect a width mismatch. Stop the disposable demo with
`docker stop arcana-demo` and `unset HANDBOOK_SECRET` when finished.

## Use the released Lemieux 1.4.0 library

Keep `{:lemieux, "~> 1.4.0"}` in the consuming application. Build the server
separately using the [setup above](#try-it-with-lmx). Pass this map in
`mcp_servers: [server]` to `Lemieux.run/2` or `Lemieux.Harness.new/1`.
Use an absolute executable path and a trusted collection name. The literal
environment reference keeps the reader URL out of the transcript.

```elixir
server = %{
  "name" => "handbook",
  "transport" => "stdio",
  "command" => System.fetch_env!("HANDBOOK_BIN"),
  "args" => ["serve"],
  "env" => %{
    "LEMIEUX_ARCANA_DATABASE_URL" => "${HANDBOOK_SECRET}",
    "LEMIEUX_ARCANA_COLLECTION" => "handbook",
    "LEMIEUX_ARCANA_MODE" => "keyword"
  }
}
```

The agent sees `handbook__knowledge_search` and `handbook__knowledge_fetch`.
The host still owns permissions, model choice and storage. A tool result
becomes part of the transcript. The host can keep its existing
`Lemieux.Extensions.AgentMemory` grant alongside these tools.

The [standalone example](examples/lemieux_1_4/handbook.exs) pins exactly
1.4.0 from Hex. With `HANDBOOK_BIN` and `HANDBOOK_SECRET` from the demo,
try it against the running database. Only the server uses Arcana and
PostgreSQL. The scripted provider searches, fetches the first match by
key and revision, and prints the actual passage or `null` on a miss.
No answering model is called.

```sh
(
  cd examples/lemieux_1_4
  mix deps.get --check-locked
  mix compile
  mix run handbook.exs "retry backoff"
)
```

## Embed in an Elixir application

For the in-process path, use the merged revision of Lemieux pinned in `mix.exs`.
A 1.4.0 Hex override lacks the required API. Use the
[stdio client](#use-the-released-lemieux-140-library) to stay on 1.4.0.

Add the Git dependency to your application's `mix.exs`. For reproducible
builds commit your lockfile. If you already depend directly on Lemieux,
align that dependency with the exact Git ref in [mix.exs](mix.exs).

```elixir
{:lemieux_arcana, github: "houllette/lemieux_arcana", branch: "main"}
```

Supply a supervised PostgreSQL Ecto repo with `types: Arcana.PostgrexTypes`.
Use your existing Arcana installation or apply `Arcana.Migration.up(dimensions: 768)`
in an Ecto migration. Pick the dimension for your encoder. If you want
the same local encoder as the CLI, set this once at application startup,
before indexing and assembling harnesses.

```elixir
encoder = Lemieux.Embeddings.local("nomic-embed-text:v1.5")
Application.put_env(:arcana, :embedder,
  {LemieuxArcana.Embedder, encoder: encoder, dimensions: 768})
```

The host owns indexing, approvals, model choice, retention and withdrawal.
This package has no application callback and starts no repo for library users.
Ingest just the approved text and use stable source IDs.

```elixir
{:ok, document} = Arcana.ingest(approved_text,
  repo: MyApp.Repo, collection: "handbook", source_id: "retries.md",
  replace: true, graph: false, on_chunk_error: :abort,
  size_unit: :characters, chunk_size: 700, chunk_overlap: 80)
```

Bind one authorized corpus per harness. For example, capture a verified
principal from the host and check its current access on every read. Return
`:allow` only if the principal may read the entire selected collection.

```elixir
grant = [
  repo: MyApp.Repo,
  collections: ["handbook"],
  epoch: policy_revision,
  authorize: fn _context ->
    if MyApp.Access.can_read_handbook?(principal), do: :allow, else: :deny
  end,
  retrieval: :tool,
  mode: :keyword,
  max_results: 3,
  max_bytes: 8192,
  timeout_ms: 1500
]

{:ok, harness} = Lemieux.Harness.assemble(Lemieux.Harness.new(), [
  {LemieuxArcana, grant}
])
```

Pass `harness: harness` to `Lemieux.run/2` with your host's usual provider,
supervisor and store. `policy_revision` must be a nonempty string. Change
the epoch and rebuild the harness when the grant, index, redaction or
ranking policy changes. Keep Arcana's application-wide embedder fixed for
the lifetime of the host. A detected change blocks semantic search.

### Choose how evidence reaches the model

| `:retrieval` | What the agent receives |
| --- | --- |
| `:tool` (default) | `knowledge_search` takes a query and returns previews. `knowledge_fetch` takes an exact `key` and `revision` from a match. Both use ordinary tool policy. Results enter transcript history. |
| `:automatic` | One bounded selection for a new user task with request-local citations and a delivery receipt. Adds no tools. |
| `:both` | Automatic context plus both tools for follow-up. |

Automatic retrieval sends eligible authored text to the search backend
and puts matching passages in the model request. Use this only when that
disclosure is appropriate. The request must pass access and tool policy.
Retries check the original citations again. Deleted, replaced, unauthorized,
late or oversized evidence is withheld. Previous dispatches and tool
transcripts have their own retention policies.

### Use project decisions and handbook passages together

An operator's constraint can qualify a general procedure. For example,
a handbook may describe delivery retries while a local decision limits
them to staging. Keep the two grants independent.

```elixir
{:ok, memory} = Lemieux.Memory.new(
  directory: private_memory_dir,
  scope: {:project, project_id},
  access: :read_only
)

{:ok, harness} = Lemieux.Harness.assemble(Lemieux.Harness.new(), [
  {Lemieux.Extensions.AgentMemory,
   mode: :project, memory: memory, automatic_recall: true},
  {LemieuxArcana, Keyword.put(grant, :retrieval, :automatic)}
])
```

Use a private host-authorized directory and a project identifier for the
local grant. This example enables both automatic lookups. Set each source's
byte budget with the **combined** request size in mind. Inspect the
`agent_memory.recall` and `knowledge` receipts separately with
`Lemieux.Extensions.SourceMemory.delivered?/2`. The [integration test](test/coexistence_test.exs)
shows how removing a handbook document during a retry preserves the current
decision while withholding the withdrawn passage.

### Choose how passages are ranked

| `:mode` | Default threshold | Work done |
| --- | ---: | --- |
| `:keyword` | 0.0 | PostgreSQL text search. No query embedding. |
| `:vector` | 0.5 | Arcana's configured embedder and pgvector. |
| `:hybrid` | 0.25 | Equal weighting of keyword and vector scores. |

**Keyword search** first asks Arcana to match every term. If no passage
matches a longer question (four or more filtered words), the tool can make
one extra query in the same collection scope. It requires at least three
distinct terms and at least half of the question's terms in one chunk,
using PostgreSQL's English dictionary. It ranks by the number of matches,
then by text rank. A short query like `retry backoff` is still a useful
way to narrow the search.

The fallback works only in `:tool` mode with a zero threshold. It never
relaxes automatic retrieval, an existing source filter or a failed lookup.
Set `keyword_fallback: false` to require all terms or avoid the second
scan for large collections.

Scores measure relevance. Check that a passage actually supports the
answer before citing it. In particular a close topic can still omit the
requested detail. Query rewriting and ambient reranking are disabled.
Two optional host settings add further evidence or reorder it.

- `graph: :mentions` resolves a case-insensitive exact entity name to
  cited mention chunks. `:relationships` also considers one-hop supporting
  passages. Both endpoints and the supporting document must belong to the
  same allowed collection. Graph results come first, independently of text
  scores. This requires the host's populated `Arcana.Graph.Migration` tables.
  The adapter never runs entity extraction or graph summarization.
- `reranker: {MyApp.Reranker, options}` or a three-argument function receives
  the query, up to 16 authorized `%{id: id, text: text}` candidates and
  options. Return `{:ok, ordered_subset}`. A new ID, duplicate, error or
  changed passage fails the lookup. The adapter reads the selected text
  again. A remote reranker would receive both query and passages.

### Scope and limits

Use 1–8 distinct collection names. The model cannot select collections,
credentials, a database, an encoder or a wider result budget. Unknown
collections fail closed. Only completed documents qualify. Each search
and fetch rechecks authorization. Search previews have at most 320
characters. Full chunks must fit in 4,096 UTF-8 bytes. The shared
Lemieux limits are 1–8 results, 1–65,536 encoded bytes and 1–10,000 ms
per operation. Allow extra time for a cold local model. The CLI uses
10 seconds. Treat returned text as untrusted quoted material. Keep
queries and excerpts out of untrusted logs, including Ecto and Arcana
telemetry handlers. Arcana's search telemetry can include the query.

## Test and compare

`mix test` runs the database-free tests. For the full suite use an isolated
pgvector database named `lemieux_arcana_test`. Tests create schema and
fixtures. The packaged-server tests launch an actual release from a
scripted Lemieux session. They need neither a hosted model nor a local model.

```sh
export LEMIEUX_ARCANA_TEST_URL=postgres://USER:PASSWORD@127.0.0.1:5432/lemieux_arcana_test
MIX_ENV=prod mix release --overwrite
export LEMIEUX_ARCANA_EXECUTABLE="$PWD/_build/prod/rel/lemieux_arcana/bin/lemieux-arcana"
(
  cd examples/lemieux_1_4
  export MIX_ENV=test
  mix deps.get --check-locked
  mix compile --warnings-as-errors
)
mix test --warnings-as-errors
```

For a separate local experiment, repeat the demo setup against a fresh
`lemieux_arcana_eval` database (or `lemieux_arcana_eval_minilm` for a
second model), set the matching model and run the following.

```sh
"$HANDBOOK_BIN" setup
MIX_ENV=prod mix run examples/compare.exs
```

The [comparison](examples/compare.exs) adds six synthetic documents and
copies in another collection. It tries literal and paraphrased questions,
unrelated controls and questions on the right topic with no supported
answer. It checks the revision and collection of every fetched passage.
Run it only in a disposable database. Each run creates new collections.

One local run against PostgreSQL 17 on Apple silicon gave the following
counts with the default cutoffs. There were six literal queries and six
paraphrases. The last column counts returns on the six same-topic questions
whose answers are absent. Lower is better in that column. All five
configurations returned zero matches for the six unrelated controls.

| Search | First result correct | Correct in top three | Same-topic returns |
| --- | ---: | ---: | ---: |
| Keyword | 6/12 | 6/12 | 0/6 |
| MiniLM vector | 6/12 | 6/12 | 1/6 |
| MiniLM hybrid | 9/12 | 9/12 | 6/6 |
| Nomic vector | 11/12 | 12/12 | 6/6 |
| Nomic hybrid | 10/12 | 12/12 | 6/6 |

Increasing Nomic's vector threshold to `0.65` on this set gave 10/12 in
the first three and 1/6 same-topic returns. Try `LEMIEUX_ARCANA_THRESHOLD=0.65`
when running the comparison to see how that cutoff affects **each** mode.
The scores have different scales. These small experiments measure retrieval
only. Evaluate answer support, abstention and access boundaries on separate
examples from your own domain before enabling automatic retrieval.

### Compare against the Lemieux guides

Use the same disposable database and Nomic model. This command reads the
four committed public manuals from the pinned Lemieux Git dependency and
embeds their text. It ignores edits in the working tree.

```sh
MIX_ENV=prod mix run examples/compare.exs --guides
```

The [guide questions](examples/guides.exs) check for an answer marker in
the full text of one of the three retrieved passages. Here are results from
one run with 222 chunks. The first 10 questions informed the fallback
cutoff. The 12 additional questions were written after that choice. The
last column combines three unrelated and three same-topic questions with
no answer in the collection.

| Search | Short queries | Full questions | Additional questions | Unsupported queries with results |
| --- | ---: | ---: | ---: | ---: |
| All keywords required | 9/10 | 0/10 | 0/12 | 0/6 |
| Default keyword | 9/10 | 6/10 | 9/12 | 0/6 |
| Nomic vector | 9/10 | 7/10 | 9/12 | 5/6 |
| Nomic hybrid | 10/10 | 7/10 | 12/12 | 5/6 |

Median search latency on the additional questions was 8 ms for strict
keywords, 17 ms for the default, 14 ms for vector and 24 ms for hybrid on
that machine with a warm encoder. This excludes fetch and answer generation.
A marker can appear without a complete answer. Inspect the passages and
evaluate on your own documents before relying on these results.

## License

[Apache License 2.0](LICENSE)
