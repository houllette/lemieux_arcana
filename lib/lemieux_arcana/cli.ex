defmodule LemieuxArcana.CLI do
  @moduledoc """
  Entry point for the optional local release. No database or encoder
  configuration is installed when this package is used as a library.
  """
  alias Lemieux.Embeddings
  alias Lemieux.Extensions.Knowledge
  alias LemieuxArcana.CLI.{Install, Repo}
  alias LemieuxArcana.{Embedder, MCP}

  @models %{"all-minilm:22m" => 384, "nomic-embed-text:v1.5" => 768}
  @modes %{"keyword" => :keyword, "vector" => :vector, "hybrid" => :hybrid}
  @max_file 1_048_576
  @help """
  lemieux-arcana setup | ingest SOURCE_ID FILE | search QUERY | serve

  Set LEMIEUX_ARCANA_DATABASE_URL to a local PostgreSQL URL.
  Set LEMIEUX_ARCANA_COLLECTION to a single authorized collection name.
  Setup, ingest and semantic search need LEMIEUX_ARCANA_MODEL
  (all-minilm:22m or nomic-embed-text:v1.5). Use the same model throughout.
  LEMIEUX_ARCANA_PORT defaults to 11434 on 127.0.0.1.
  LEMIEUX_ARCANA_MODE selects keyword (default), vector or hybrid search.
  LEMIEUX_ARCANA_THRESHOLD optionally sets the minimum score from 0 to 1.
  LEMIEUX_ARCANA_KEYWORD_FALLBACK=off requires an all-term keyword match.
  """

  @doc "Start the isolated release host. All diagnostics go to stderr."
  @spec main(args :: [String.t()]) :: :ok
  def main(args) when args in [[], ["--help"], ["help"]], do: IO.puts(@help)

  def main(args) do
    # Ecto errors can contain credentials, statements and parameters.
    # Keep standard output reserved for JSON, including during startup.
    :logger.set_primary_config(:level, :none)
    :io.setopts(:standard_io, [:binary, encoding: :latin1])

    case run(args, System.get_env()) do
      :ok ->
        :ok

      {:error, message} ->
        IO.puts(:stderr, "lemieux-arcana: " <> message)
        System.halt(1)
    end
  end

  @doc false
  @spec run(args :: [String.t()], env :: map()) :: :ok | {:error, String.t()}
  def run(args, env) do
    with {:ok, config} <- config(args, env),
         {:ok, _} <- Application.ensure_all_started(:lemieux_arcana),
         :ok <- configure_encoder(config),
         {:ok, repo} <- Repo.start_link(config.repo) do
      try do
        with :ok <- prepare_index(config), do: execute(config)
      after
        Supervisor.stop(repo)
      end
    else
      {:error, problem} when is_binary(problem) -> {:error, problem}
      _ -> failure()
    end
  rescue
    _ -> failure()
  catch
    :exit, _ -> failure()
  end

  defp failure,
    do: {:error, "operation failed. Check local database, schema, permissions and model."}

  defp configure_encoder(%{embedder: nil}), do: :ok
  defp configure_encoder(config), do: Application.put_env(:arcana, :embedder, config.embedder)

  @doc false
  @spec config(args :: [String.t()], env :: map()) :: {:ok, map()} | {:error, String.t()}
  def config(args, env) do
    with {:ok, operation} <- operation(args),
         {:ok, mode} <- Map.fetch(@modes, Map.get(env, "LEMIEUX_ARCANA_MODE", "keyword")),
         name when is_binary(name) and byte_size(name) in 1..128 <-
           env["LEMIEUX_ARCANA_COLLECTION"],
         true <- String.valid?(name) and String.trim(name) != "",
         {:ok, threshold} <- threshold(env["LEMIEUX_ARCANA_THRESHOLD"]),
         {:ok, fallback} <- fallback(Map.get(env, "LEMIEUX_ARCANA_KEYWORD_FALLBACK", "on")),
         {:ok, repo} <- connection(env["LEMIEUX_ARCANA_DATABASE_URL"], operation),
         {:ok, embedder} <- encoder(operation, mode, env) do
      {:ok,
       %{
         args: args,
         repo: repo,
         embedder: embedder,
         collection: name,
         mode: mode,
         threshold: threshold,
         keyword_fallback: fallback
       }}
    else
      {:error, message} -> {:error, message}
      _ -> {:error, "invalid collection or search mode. See --help."}
    end
  end

  defp fallback("on"), do: {:ok, true}
  defp fallback("off"), do: {:ok, false}
  defp fallback(_), do: {:error, "LEMIEUX_ARCANA_KEYWORD_FALLBACK must be on or off."}

  defp threshold(nil), do: {:ok, nil}

  defp threshold(value) do
    case Float.parse(value) do
      {number, ""} when number >= 0 and number <= 1 -> {:ok, number}
      _ -> {:error, "LEMIEUX_ARCANA_THRESHOLD must be between 0 and 1."}
    end
  end

  defp operation(["setup"]), do: {:ok, :write}
  defp operation(["ingest", source, _]) when byte_size(source) in 1..180, do: {:ok, :write}
  defp operation(["serve"]), do: {:ok, :read}
  defp operation(["search", _ | _]), do: {:ok, :read}
  defp operation(_), do: {:error, "invalid arguments. See --help."}

  defp connection(url, operation) do
    with true <- is_binary(url),
         {:ok, %URI{scheme: scheme, host: host, path: "/" <> db, query: nil, fragment: nil}} <-
           URI.new(url),
         true <-
           scheme in ["postgres", "postgresql"] and host in ["localhost", "127.0.0.1", "::1"] and
             db != "" do
      params =
        if operation == :read,
          do: [default_transaction_read_only: "on", statement_timeout: "8000"],
          else: []

      {:ok,
       [
         url: url,
         log: false,
         types: Arcana.PostgrexTypes,
         pool_size: 4,
         migration_source: "lemieux_arcana_migrations",
         parameters: params
       ]}
    else
      _ -> {:error, "set LEMIEUX_ARCANA_DATABASE_URL to a loopback PostgreSQL URL."}
    end
  end

  defp encoder(:read, :keyword, _), do: {:ok, nil}

  defp encoder(_, _, env) do
    model = env["LEMIEUX_ARCANA_MODEL"]

    with {:ok, size} <- Map.fetch(@models, model),
         {port, ""} when port in 1..65_535 <-
           Integer.parse(Map.get(env, "LEMIEUX_ARCANA_PORT", "11434")) do
      {:ok, {Embedder, encoder: Embeddings.local(model, port), dimensions: size}}
    else
      _ -> {:error, "set a supported local embedding model and port. See --help."}
    end
  end

  defp prepare_index(%{args: ["setup"]} = config) do
    case Ecto.Migrator.up(Repo, 1, Install, log: false) do
      state when state in [:ok, :already_up] -> check_index(config.embedder)
      _ -> failure()
    end
  end

  defp prepare_index(config), do: check_index(config.embedder)

  # The migrator skips an applied migration. Check the actual index even
  # on repeat setup and before sending any text to a local model.
  defp check_index(nil), do: :ok

  defp check_index(embedder) do
    expected = Arcana.Embedder.dimensions(embedder)

    query = """
    SELECT atttypmod FROM pg_attribute
      WHERE attrelid = 'arcana_chunks'::regclass AND attname = 'embedding'
        AND atttypid = 'vector'::regtype AND NOT attisdropped
    """

    case Ecto.Adapters.SQL.query(Repo, query, []) do
      {:ok, %{rows: [[^expected]]}} ->
        :ok

      {:ok, _} ->
        {:error, "index dimensions differ from the selected model. Use a fresh database."}

      _ ->
        failure()
    end
  end

  defp execute(%{args: ["setup"]}), do: output(%{"schema" => "ready"})

  defp execute(%{args: ["ingest", id, path]} = config) do
    with true <- safe_source?(id),
         {:ok, text} <- read_document(path),
         {:ok, doc} <-
           Arcana.ingest(text,
             repo: Repo,
             collection: config.collection,
             source_id: id,
             replace: true,
             on_chunk_error: :abort,
             graph: false,
             size_unit: :characters,
             chunk_size: 700,
             chunk_overlap: 80,
             max_chunk_chars: 2048
           ) do
      output(%{"document_id" => doc.id, "chunks" => doc.chunk_count})
    else
      false ->
        {:error, "use a public source ID without control characters."}

      {:error, :invalid_file} ->
        {:error, "expected one regular UTF-8 .txt or .md file up to 1 MiB."}

      _ ->
        failure()
    end
  end

  defp execute(config) do
    opts = [
      repo: Repo,
      collections: [config.collection],
      mode: config.mode,
      keyword_fallback: config.keyword_fallback,
      epoch: "local-v1",
      timeout_ms: 10_000,
      authorize: fn
        %{principal: :local} -> :allow
        _ -> :deny
      end
    ]

    opts = if config.threshold, do: Keyword.put(opts, :threshold, config.threshold), else: opts
    {:ok, state} = LemieuxArcana.init(opts)
    context = %{principal: :local}

    case config.args do
      ["serve"] ->
        MCP.serve(MCP.new(state, context))

      ["search" | words] ->
        [search, _] = Knowledge.tools(state)

        case Knowledge.call(search, %{"query" => Enum.join(words, " ")}, context) do
          {:ok, data} -> output(data)
          {:error, reason} -> {:error, "search unavailable (#{reason})."}
        end
    end
  end

  defp output(data), do: IO.binwrite([JSON.encode!(data), "\n"])

  defp safe_source?(source),
    do:
      String.valid?(source) and String.trim(source) != "" and
        not String.match?(source, ~r/\p{C}/u)

  @doc false
  @spec read_document(path :: Path.t()) :: {:ok, String.t()} | {:error, :invalid_file}
  def read_document(path) do
    with true <- Path.extname(path) in [".txt", ".md"],
         {:ok, %{type: :regular, size: size}} when size in 1..@max_file <- File.lstat(path),
         {:ok, text} when is_binary(text) and byte_size(text) <= @max_file <-
           File.open(path, [:read, :binary], &IO.binread(&1, @max_file + 1)),
         true <-
           String.valid?(text) and String.trim(text) != "" and not String.contains?(text, <<0>>) do
      {:ok, text}
    else
      _ -> {:error, :invalid_file}
    end
  end
end
