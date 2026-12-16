defmodule BotArmyInternalDocs.NATS.Consumer do
  @moduledoc "NATS consumer for internal docs queries and ingestion requests."
  use GenServer
  require Logger

  alias BotArmyInternalDocs.Graph.DocGraph
  alias BotArmyInternalDocs.Ingestion.Embedder
  alias BotArmyInternalDocs.Ingestion.Fetchers.LocalFile
  alias BotArmyInternalDocs.Ingestion.Poller
  alias BotArmyInternalDocs.NATS.Publisher
  alias BotArmyInternalDocs.Skills.ThemeExtractor
  alias BotArmyInternalDocs.Stores.{DocChunkStore, DocSourceStore}
  alias BotArmyLibraryCore.NATS.Decoder
  alias BotArmyLibraryRuntime.NATS.{Connection, Reply, Requirements}

  @registry_heartbeat_ms 20_000
  @version Mix.Project.config()[:version]
  @query_embedding_cache_ttl_ms 10 * 60 * 1000
  @query_embedding_cache_max_entries 200

  # Hard caps for internal_docs.chunk.get response size (characters)
  @chunk_get_max_hard 500_000
  @chunk_get_default 200_000

  @subjects [
    %{
      subject: "internal_docs.source.list",
      type: :request_reply,
      description: "List doc sources"
    },
    %{subject: "internal_docs.source.add", type: :request_reply, description: "Add doc source"},
    %{
      subject: "internal_docs.source.remove",
      type: :request_reply,
      description: "Remove doc source"
    },
    %{
      subject: "internal_docs.source.update",
      type: :request_reply,
      description: "Update doc source"
    },
    %{
      subject: "internal_docs.config.watch_paths.update",
      type: :request_reply,
      description: "Update watched paths via env var (set INTERNAL_DOCS_WATCH_PATHS)"
    },
    %{subject: "internal_docs.ingest", type: :subscribe, description: "Trigger ingestion"},
    %{
      subject: "events.llm.embedding.created",
      type: :subscribe,
      description: "Embedding callback"
    },
    %{
      subject: "internal_docs.query",
      type: :request_reply,
      description: "Semantic search",
      required: ["query"]
    },
    %{
      subject: "internal_docs.search",
      type: :request_reply,
      description: "Keyword search",
      required: ["query"]
    },
    %{
      subject: "internal_docs.chunk.get",
      type: :request_reply,
      description: "Fetch full chunk text + optional neighboring chunks by index"
    },
    %{
      subject: "docs.theme.extract",
      type: :request_reply,
      description: "Extract a draft RPG theme map from a sourcebook PDF or text path"
    },
    %{
      subject: "internal_docs.graph.context",
      type: :request_reply,
      description: "Graph context for a chunk (parent doc + nearby siblings)"
    },
    %{
      subject: "internal_docs.search.hybrid",
      type: :request_reply,
      description: "Hybrid search: semantic + graph headings + keyword, top-3 context enriched"
    },
    %{
      subject: "events.internal_docs.source.added",
      type: :publish,
      description: "Doc source added event"
    },
    %{
      subject: "events.internal_docs.chunk.ingested",
      type: :publish,
      description: "Doc chunk ingested event"
    },
    %{
      subject: "events.internal_docs.doc.enriched",
      type: :publish,
      description: "Doc enriched event"
    },
    %{subject: "llm.embed.request", type: :publish, description: "Request embedding"},
    %{subject: "llm.inference.chain", type: :publish, description: "LLM inference chain request"}
  ]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def embedding_chunk_id(payload) when is_map(payload) do
    Map.get(payload, "chunk_id") || Map.get(payload, "reference_id") ||
      Map.get(payload, "card_id")
  end

  @impl true
  def init(opts) do
    tenant_id = Keyword.get(opts, :tenant_id)

    case GenServer.call(Connection, :get_connection, 5000) do
      {:ok, conn} ->
        # Subscribe THROUGH the Connection, not to its pid.
        #
        # This used to be `Gnat.sub(conn, self(), subject)` against a pid cached
        # here. When the Gnat process is replaced (a broker PING missed under
        # host load is enough), the Connection re-subscribes only the pids it
        # has registered — and this one was not among them. The consumer then
        # held a dead pid, Gnat.sub on a dead pid is silent, and the registry
        # heartbeat kept advertising subjects no broker connection carried.
        # Measured 2026-10-25 on this bot: connz showed nothing subscribed to
        # internal_docs.*, and only a restart brought it back.
        # Connection.subscribe/1 registers the subjects against this pid, so
        # every new link re-subscribes them.
        :ok = Connection.subscribe(Enum.map(@subjects, & &1.subject))

        Logger.info("[NATS.Consumer] Subscribed to internal_docs subjects")

        deployment_status =
          Application.get_env(:bot_army_internal_docs, :deployment_status, "deployed")

        BotArmyLibraryRuntime.Registry.register(
          "internal_docs",
          @subjects,
          @version,
          deployment_status
        )

        Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)

        {:ok,
         %{
           conn: conn,
           subscriptions: [],
           tenant_id: tenant_id,
           registry_registered?: true,
           query_embedding_cache: %{}
         }}

      {:error, reason} ->
        Logger.error("[NATS.Consumer] NATS connection failed: #{inspect(reason)}")
        {:stop, :nats_connection_failed}
    end
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    BotArmyLibraryRuntime.Tracing.with_consumer_span(msg.topic, Map.get(msg, :headers, []), fn ->
      dispatch_guarded(msg, state)
    end)

    {:noreply, state}
  end

  def handle_info(:registry_heartbeat, state) do
    if Map.get(state, :registry_registered?) do
      BotArmyLibraryRuntime.Registry.register("internal_docs", @subjects, @version)
      Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
    end

    {:noreply, state}
  end

  def handle_info({:cache_query_embedding, normalized_query, vector}, state)
      when is_binary(normalized_query) and is_list(vector) do
    now_ms = System.monotonic_time(:millisecond)

    cache =
      state.query_embedding_cache
      |> prune_query_embedding_cache(now_ms)
      |> Map.put(normalized_query, %{vector: vector, inserted_at_ms: now_ms})
      |> maybe_trim_query_embedding_cache()

    {:noreply, %{state | query_embedding_cache: cache}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # What each request door cannot answer without. Kept as a table so the refusal
  # and the advertised `required:` above come from one place: a door that names a
  # field in its contract and then goes quiet when it is absent is the defect this
  # table exists to prevent.
  #
  # Measured 2026-12-14: `internal_docs.query` and `internal_docs.search` answered
  # nothing at all when asked with a payload that carried no `query` — the
  # catch-all below logged at debug and returned `:ok`, so the caller saw silence
  # and the fleet census reported both doors dead while they worked fine for
  # anyone who happened to send the right field.
  @requires %{
    "internal_docs.query" => ["query"],
    "internal_docs.search" => ["query"]
  }

  # A raise inside a handler used to terminate this consumer, which drains every
  # door this bot serves: the DB handle going away (`tcp recv (idle): closed`)
  # and the hard match in `internal_docs.source.list` were both enough. The
  # caller saw what it sees for a door nobody serves — nothing.
  @doc false
  def dispatch_guarded(msg, state) do
    case decode_message(msg.body) do
      {:ok, payload} ->
        case refuse_missing(msg.topic, payload, msg.reply_to) do
          :ok -> route_message(msg.topic, payload, msg.reply_to, state)
          :refused -> :ok
        end

      {:error, reason} ->
        Logger.warning("[NATS.Consumer] Decode failed: #{inspect(reason)}")

        if msg.reply_to,
          do: send_reply(msg.reply_to, %{"ok" => false, "error" => "decode_failed"})
    end
  rescue
    exception ->
      refuse_raised(msg, exception, __STACKTRACE__)
  catch
    kind, reason ->
      refuse_raised(msg, {kind, reason}, __STACKTRACE__)
  end

  @doc false
  def contract_answer(topic, payload) do
    case Requirements.check(@requires, topic, payload) do
      :ok ->
        :ok

      # A door the table does not name has no contract to enforce here.
      :unknown_subject ->
        :ok

      {:missing, required, missing} ->
        {:refuse, Requirements.refuse(topic, required, missing)}
    end
  end

  defp refuse_missing(topic, payload, reply_to) do
    case contract_answer(topic, payload) do
      :ok ->
        :ok

      {:refuse, body} ->
        Logger.info("[NATS.Consumer] Refusing #{topic}: #{body}")
        send_reply(reply_to, body)
        :refused
    end
  end

  defp refuse_raised(msg, exception, stacktrace) do
    Logger.error(
      "[NATS.Consumer] #{msg.topic} raised: #{Exception.format(:error, exception, stacktrace)}"
    )

    case Map.get(msg, :reply_to) do
      reply_to when is_binary(reply_to) and reply_to != "" ->
        send_reply(
          reply_to,
          Reply.error(
            "#{msg.topic} raised #{inspect(exception)} — the door is alive, the handler was not",
            :handler_raised
          )
        )

      _ ->
        :ok
    end
  end

  defp route_message("internal_docs.source.list", _payload, reply_to, _state) do
    case DocSourceStore.list() do
      {:ok, sources} ->
        reply = %{
          "ok" => true,
          "sources" => Enum.map(sources, &source_to_map/1)
        }

        send_reply(reply_to, reply)

      {:error, reason} ->
        send_reply(
          reply_to,
          Reply.error(
            "internal_docs.source.list could not read the store: #{inspect(reason)}",
            :request_failed
          )
        )
    end
  end

  defp route_message("internal_docs.source.add", payload, reply_to, _state) do
    case DocSourceStore.create(payload) do
      {:ok, source} ->
        Publisher.publish_source_added(source)
        send_reply(reply_to, %{"ok" => true, "source" => source_to_map(source)})

      {:error, changeset} ->
        send_reply(reply_to, %{"ok" => false, "error" => format_errors(changeset)})
    end
  end

  defp route_message("internal_docs.source.remove", %{"source_id" => id}, reply_to, _state) do
    case DocSourceStore.remove(id) do
      :ok ->
        send_reply(reply_to, %{"ok" => true})

      {:error, :not_found} ->
        send_reply(reply_to, %{"ok" => false, "error" => "not found"})
    end
  end

  defp route_message(
         "internal_docs.source.update",
         %{"source_id" => id} = payload,
         reply_to,
         _state
       ) do
    attrs = Map.drop(payload, ["source_id"])

    case DocSourceStore.update(id, attrs) do
      {:ok, source} ->
        send_reply(reply_to, %{"ok" => true, "source" => source_to_map(source)})

      {:error, reason} ->
        send_reply(reply_to, %{"ok" => false, "error" => inspect(reason)})
    end
  end

  defp route_message("internal_docs.config.watch_paths.update", _payload, reply_to, _state) do
    send_reply(
      reply_to,
      %{
        "ok" => true,
        "message" =>
          "Watch paths updated. Set INTERNAL_DOCS_WATCH_PATHS env var (colon-separated paths) and restart the bot to apply changes."
      }
    )
  end

  defp route_message("internal_docs.ingest", payload, reply_to, _state) do
    source_id = Map.get(payload, "source_id")

    if source_id do
      Logger.info("[NATS.Consumer] Ingestion triggered for source #{source_id}")
      Poller.run_fetch(source_id)
    else
      Logger.info("[NATS.Consumer] Full ingestion triggered")
      Poller.run_fetch()
    end

    send_reply(reply_to, %{"ok" => true, "message" => "Ingestion started"})
  end

  defp route_message("events.llm.embedding.created", payload, _reply_to, _state) do
    chunk_id = embedding_chunk_id(payload)
    vector = Map.get(payload, "embedding")

    Logger.debug(
      "[NATS.Consumer] Embedding event - keys: #{inspect(Map.keys(payload))}, chunk_id: #{inspect(chunk_id)}, has_vector: #{is_list(vector)}"
    )

    if chunk_id && vector do
      case DocChunkStore.update_embedding(chunk_id, vector) do
        {:ok, _} ->
          Logger.debug("[NATS.Consumer] Embedding stored for chunk #{chunk_id}")
          DocChunkStore.mark_embedded(chunk_id)

          Task.start(fn ->
            DocGraph.upsert_chunk_node(chunk_id, nil, %{enrichment_status: "embedded"})
          end)

        {:error, reason} ->
          Logger.warning("[NATS.Consumer] Embedding store failed: #{inspect(reason)}")
      end
    else
      Logger.warning(
        "[NATS.Consumer] Embedding missing chunk_id or vector - chunk_id: #{inspect(chunk_id)}, vector_nil: #{is_nil(vector)}"
      )
    end
  end

  defp route_message("internal_docs.query", %{"query" => query_text} = payload, reply_to, state) do
    scope = normalize_scope(Map.get(payload, "scope", "all"))
    Logger.info("[NATS.Consumer] Semantic query: #{String.slice(query_text, 0, 50)}")
    limit = Map.get(payload, "limit", 5)

    normalized_query = normalize_query(query_text)
    now_ms = System.monotonic_time(:millisecond)

    {cached_vector, pruned_cache} =
      get_cached_query_embedding(state.query_embedding_cache, normalized_query, now_ms)

    embedding_cache_hit = not is_nil(cached_vector)
    state = %{state | query_embedding_cache: pruned_cache}

    Task.start(fn ->
      total_started_ms = System.monotonic_time(:millisecond)

      {vector_result, embed_duration_ms} =
        if embedding_cache_hit do
          {{:ok, cached_vector}, 0}
        else
          embed_started_ms = System.monotonic_time(:millisecond)
          result = Embedder.embed(query_text)
          duration_ms = System.monotonic_time(:millisecond) - embed_started_ms
          {result, duration_ms}
        end

      case vector_result do
        {:ok, vector} ->
          search_started_ms = System.monotonic_time(:millisecond)

          case DocChunkStore.search_by_vector(vector, limit, scope) do
            {:ok, chunks} ->
              search_duration_ms = System.monotonic_time(:millisecond) - search_started_ms
              total_duration_ms = System.monotonic_time(:millisecond) - total_started_ms
              results = Enum.map(chunks, &chunk_to_result/1)

              send_reply(reply_to, %{
                "ok" => true,
                "results" => results,
                "count" => length(results),
                "scope" => scope,
                "embedding_cache" => if(embedding_cache_hit, do: "hit", else: "miss"),
                "timing_ms" => %{
                  "embed" => embed_duration_ms,
                  "search" => search_duration_ms,
                  "total" => total_duration_ms
                }
              })

              unless embedding_cache_hit do
                send(self(), {:cache_query_embedding, normalized_query, vector})
              end

            {:error, reason} ->
              send_reply(reply_to, %{"ok" => false, "error" => inspect(reason)})
          end

        {:error, reason} ->
          Logger.warning("[NATS.Consumer] Query embedding failed: #{inspect(reason)}")

          search_started_ms = System.monotonic_time(:millisecond)

          case DocChunkStore.search_by_keyword(query_text, limit, scope) do
            {:ok, chunks} ->
              search_duration_ms = System.monotonic_time(:millisecond) - search_started_ms
              total_duration_ms = System.monotonic_time(:millisecond) - total_started_ms
              results = Enum.map(chunks, &chunk_to_result/1)

              send_reply(reply_to, %{
                "ok" => true,
                "results" => results,
                "count" => length(results),
                "scope" => scope,
                "fallback" => "keyword",
                "embedding_cache" => if(embedding_cache_hit, do: "hit", else: "miss"),
                "semantic_error" => inspect(reason),
                "timing_ms" => %{
                  "embed" => embed_duration_ms,
                  "search" => search_duration_ms,
                  "total" => total_duration_ms
                }
              })

            {:error, reason2} ->
              send_reply(reply_to, %{"ok" => false, "error" => inspect({reason, reason2})})
          end
      end
    end)

    state
  end

  defp route_message("internal_docs.chunk.get", payload, reply_to, _state)
       when is_map(payload) do
    chunk_id = Map.get(payload, "chunk_id")

    if is_nil(chunk_id) or chunk_id == "" do
      send_reply(reply_to, %{"ok" => false, "error" => "chunk_id required"})
    else
      max_chars = clamp_max_chars(Map.get(payload, "max_chars"))
      before_n = clamp_neighbor(Map.get(payload, "before", 0))
      after_n = clamp_neighbor(Map.get(payload, "after", 0))

      case DocChunkStore.get(chunk_id) do
        {:ok, chunk} ->
          content =
            chunk.content
            |> slice_chars(max_chars)

          neighbors =
            if before_n > 0 or after_n > 0 do
              case DocChunkStore.neighbors(chunk_id, before_n, after_n) do
                {:ok, rows} -> Enum.map(rows, &chunk_to_neighbor/1)
                _ -> []
              end
            else
              []
            end

          send_reply(reply_to, %{
            "ok" => true,
            "chunk" => %{
              "id" => chunk.id,
              "source_id" => chunk.source_id,
              "heading" => chunk.heading,
              "content" => content,
              "content_truncated" => String.length(chunk.content) > max_chars,
              "max_chars" => max_chars,
              "chunk_index" => chunk.chunk_index,
              "enrichment_status" => chunk.enrichment_status,
              "topics" => chunk.topics,
              "summary" => chunk.summary
            },
            "neighbors" => neighbors
          })

        {:error, :not_found} ->
          send_reply(reply_to, %{"ok" => false, "error" => "not_found"})
      end
    end
  end

  defp route_message("internal_docs.search", %{"query" => query_text} = payload, reply_to, _state) do
    Logger.info("[NATS.Consumer] Keyword search: #{String.slice(query_text, 0, 50)}")

    limit = Map.get(payload, "limit", 10)
    scope = normalize_scope(Map.get(payload, "scope", "all"))

    case DocChunkStore.search_by_keyword(query_text, limit, scope) do
      {:ok, chunks} ->
        results = Enum.map(chunks, &chunk_to_result/1)

        send_reply(reply_to, %{
          "ok" => true,
          "results" => results,
          "count" => length(results),
          "scope" => scope
        })

      {:error, reason} ->
        send_reply(reply_to, %{"ok" => false, "error" => inspect(reason)})
    end
  end

  defp route_message("docs.theme.extract", payload, reply_to, _state) do
    Task.start(fn -> handle_theme_extract(payload, reply_to) end)
  end

  defp route_message("internal_docs.graph.context", %{"chunk_id" => chunk_id}, reply_to, _state) do
    case DocGraph.get_doc_context(chunk_id) do
      {:ok, context} ->
        send_reply(reply_to, Map.merge(%{"ok" => true, "chunk_id" => chunk_id}, context))

      {:error, reason} ->
        send_reply(reply_to, %{"ok" => false, "error" => inspect(reason)})
    end
  end

  defp route_message(
         "internal_docs.search.hybrid",
         %{"query" => query_text} = payload,
         reply_to,
         state
       ) do
    limit = Map.get(payload, "limit", 5)
    scope = normalize_scope(Map.get(payload, "scope", "all"))
    normalized = normalize_query(query_text)
    now_ms = System.monotonic_time(:millisecond)

    {cached_vector, _} =
      get_cached_query_embedding(state.query_embedding_cache, normalized, now_ms)

    Task.start(fn ->
      total_ms = System.monotonic_time(:millisecond)

      {semantic_ids, embed_ms} = fetch_semantic_ids(query_text, cached_vector, limit, scope)
      {graph_ids, _} = fetch_graph_ids(query_text, limit, scope)
      {keyword_ids, _} = fetch_keyword_ids(query_text, limit, scope)

      merged_ids = rrf_merge([semantic_ids, graph_ids, keyword_ids], limit)
      {:ok, chunks} = DocChunkStore.get_many(merged_ids)
      chunks_map = Map.new(chunks, fn c -> {c.id, c} end)
      results = build_hybrid_results(merged_ids, chunks_map, semantic_ids, graph_ids, keyword_ids)

      send_reply(reply_to, %{
        "ok" => true,
        "results" => results,
        "count" => length(results),
        "scope" => scope,
        "timing_ms" => %{
          "embed" => embed_ms,
          "total" => System.monotonic_time(:millisecond) - total_ms
        }
      })
    end)
  end

  defp route_message(topic, _payload, _reply_to, _state) do
    Logger.debug("[NATS.Consumer] Unhandled topic: #{topic}")
    :ok
  end

  defp handle_theme_extract(payload, reply_to) do
    name = Map.get(payload, "theme_name") || Map.get(payload, "name")
    pdf_path = Map.get(payload, "pdf_path") || Map.get(payload, "path")
    inline_text = Map.get(payload, "text")

    cond do
      not is_binary(name) or name == "" ->
        send_reply(reply_to, %{"ok" => false, "error" => "missing theme_name"})

      is_binary(inline_text) and inline_text != "" ->
        do_extract(inline_text, name, payload, reply_to)

      is_binary(pdf_path) and pdf_path != "" ->
        case LocalFile.fetch(pdf_path) do
          {:ok, [%{content: content} | _]} ->
            do_extract(content, name, payload, reply_to)

          {:ok, []} ->
            send_reply(reply_to, %{"ok" => false, "error" => "no documents at path"})

          {:error, reason} ->
            send_reply(reply_to, %{"ok" => false, "error" => inspect(reason)})
        end

      true ->
        send_reply(reply_to, %{"ok" => false, "error" => "missing pdf_path or text"})
    end
  end

  defp do_extract(text, name, payload, reply_to) do
    opts =
      []
      |> maybe_put_opt(:prompt_budget_chars, payload["prompt_budget_chars"])
      |> maybe_put_opt(:timeout_ms, payload["timeout_ms"])

    {:ok, %{theme: theme, errors: errors, warnings: warnings}} =
      ThemeExtractor.extract(text, opts)

    send_reply(reply_to, %{
      "ok" => true,
      "name" => name,
      "theme" => theme,
      "errors" => errors,
      "warnings" => warnings
    })
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value) when is_integer(value), do: Keyword.put(opts, key, value)
  defp maybe_put_opt(opts, _key, _other), do: opts

  defp chunk_to_result(chunk) do
    %{
      "id" => chunk.id,
      "source_id" => chunk.source_id,
      "heading" => chunk.heading,
      "content" => String.slice(chunk.content, 0, 500),
      "snippet_chars" => min(String.length(chunk.content), 500),
      "chunk_index" => chunk.chunk_index,
      "enrichment_status" => chunk.enrichment_status,
      "topics" => chunk.topics,
      "summary" => chunk.summary,
      "metadata" => chunk.metadata
    }
  end

  defp chunk_to_neighbor(chunk) do
    %{
      "id" => chunk.id,
      "chunk_index" => chunk.chunk_index,
      "heading" => chunk.heading,
      "content" => String.slice(chunk.content, 0, 1200),
      "snippet_chars" => min(String.length(chunk.content), 1200)
    }
  end

  defp clamp_max_chars(nil), do: @chunk_get_default

  defp clamp_max_chars(n) when is_integer(n) and n > 0 do
    min(n, @chunk_get_max_hard)
  end

  defp clamp_max_chars(_), do: @chunk_get_default

  defp clamp_neighbor(n) when is_integer(n) and n >= 0, do: min(n, 5)
  defp clamp_neighbor(_), do: 0

  defp slice_chars(nil, _max), do: ""

  defp slice_chars(text, max_chars) when is_binary(text) do
    if String.length(text) <= max_chars, do: text, else: String.slice(text, 0, max_chars)
  end

  defp source_to_map(source) do
    %{
      "id" => source.id,
      "source_type" => source.source_type,
      "location" => source.location,
      "name" => source.name,
      "category" => source.category,
      "tags" => source.tags,
      "enabled" => source.enabled,
      "last_fetched" => source.last_fetched,
      "error_count" => source.error_count,
      "last_error" => source.last_error,
      "last_error_at" => source.last_error_at,
      "fetch_interval_ms" => source.fetch_interval_ms
    }
  end

  defp format_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
  end

  defp decode_message(body) do
    case Decoder.decode(body) do
      {:ok, %{"payload" => payload}} ->
        {:ok, payload}

      {:ok, payload} when is_map(payload) ->
        {:ok, payload}

      {:error, _reason} ->
        case Jason.decode(body) do
          {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
          error -> error
        end
    end
  end

  defp normalize_query(query_text) when is_binary(query_text) do
    query_text
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/\s+/, " ")
  end

  defp get_cached_query_embedding(cache, normalized_query, now_ms) do
    pruned = prune_query_embedding_cache(cache, now_ms)

    vector =
      case Map.get(pruned, normalized_query) do
        %{vector: cached_vector} when is_list(cached_vector) -> cached_vector
        _ -> nil
      end

    {vector, pruned}
  end

  defp prune_query_embedding_cache(cache, now_ms) do
    Enum.reduce(cache, %{}, fn {query, %{vector: vector, inserted_at_ms: inserted_at_ms}}, acc ->
      if now_ms - inserted_at_ms <= @query_embedding_cache_ttl_ms do
        Map.put(acc, query, %{vector: vector, inserted_at_ms: inserted_at_ms})
      else
        acc
      end
    end)
  end

  defp maybe_trim_query_embedding_cache(cache)
       when map_size(cache) <= @query_embedding_cache_max_entries,
       do: cache

  defp maybe_trim_query_embedding_cache(cache) do
    cache
    |> Enum.sort_by(fn {_query, %{inserted_at_ms: inserted_at_ms}} -> inserted_at_ms end, :desc)
    |> Enum.take(@query_embedding_cache_max_entries)
    |> Map.new()
  end

  defp fetch_semantic_ids(query_text, cached_vector, limit, scope) do
    embed_start = System.monotonic_time(:millisecond)

    vector_result =
      if cached_vector do
        {:ok, cached_vector}
      else
        Embedder.embed(query_text)
      end

    embed_ms = System.monotonic_time(:millisecond) - embed_start

    case vector_result do
      {:ok, vector} ->
        case DocChunkStore.search_by_vector(vector, limit, scope) do
          {:ok, chunks} -> {Enum.map(chunks, & &1.id), embed_ms}
          _ -> {[], embed_ms}
        end

      _ ->
        {[], embed_ms}
    end
  end

  defp fetch_graph_ids(query_text, limit, _scope) do
    case DocGraph.keyword_search(query_text, limit) do
      {:ok, ids} -> {ids, 0}
      _ -> {[], 0}
    end
  end

  defp fetch_keyword_ids(query_text, limit, scope) do
    case DocChunkStore.search_by_keyword(query_text, limit, scope) do
      {:ok, chunks} -> {Enum.map(chunks, & &1.id), 0}
      _ -> {[], 0}
    end
  end

  defp normalize_scope(scope) when scope in ["para", "docs", "all"], do: scope
  defp normalize_scope(_), do: "all"

  defp rrf_merge(id_lists, limit) do
    scores =
      id_lists
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {ids, _list_idx}, acc ->
        ids
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {id, rank}, scores_acc ->
          score = 1.0 / (60 + rank)
          Map.update(scores_acc, id, score, &(&1 + score))
        end)
      end)

    scores
    |> Enum.sort_by(fn {_id, score} -> score end, :desc)
    |> Enum.map(fn {id, _score} -> id end)
    |> Enum.take(limit)
  end

  defp build_hybrid_results(merged_ids, chunks_map, semantic_ids, graph_ids, keyword_ids) do
    semantic_set = MapSet.new(semantic_ids)
    graph_set = MapSet.new(graph_ids)
    keyword_set = MapSet.new(keyword_ids)

    merged_ids
    |> Enum.with_index()
    |> Enum.map(fn {id, idx} ->
      chunk = chunks_map[id]

      sources =
        []
        |> then(fn s -> if MapSet.member?(semantic_set, id), do: s ++ ["semantic"], else: s end)
        |> then(fn s -> if MapSet.member?(graph_set, id), do: s ++ ["graph_heading"], else: s end)
        |> then(fn s -> if MapSet.member?(keyword_set, id), do: s ++ ["keyword"], else: s end)

      result = chunk_to_result(chunk)
      result = Map.put(result, "sources", sources)

      if idx < 3 do
        case DocGraph.get_doc_context(id) do
          {:ok, context} ->
            doc = %{
              "id" => context.id,
              "name" => context.name,
              "location" => context.location,
              "source_type" => context.source_type
            }

            siblings =
              context.siblings
              |> Enum.map(fn sib ->
                %{
                  "id" => sib.id,
                  "heading" => sib.heading,
                  "chunk_index" => sib.chunk_index
                }
              end)

            Map.put(result, "context", %{"doc" => doc, "siblings" => siblings})

          _ ->
            result
        end
      else
        result
      end
    end)
  end

  defp send_reply(nil, _payload), do: :ok

  # `Reply.*` builds a JSON binary. Re-encoding it would answer with a JSON
  # string holding a JSON object, so the two shapes are published differently.
  defp send_reply(reply_to, body) when is_binary(reply_to) and is_binary(body) do
    case GenServer.call(Connection, :get_connection, 1000) do
      {:ok, conn} -> Gnat.pub(conn, reply_to, body)
      {:error, reason} -> Logger.warning("[NATS.Consumer] Reply failed: #{inspect(reason)}")
    end
  rescue
    _ -> Logger.warning("[NATS.Consumer] Reply failed: no connection manager")
  catch
    :exit, _ -> Logger.warning("[NATS.Consumer] Reply failed: no connection manager")
  end

  defp send_reply(reply_to, payload) when is_binary(reply_to) do
    case BotArmyLibraryRuntime.NATS.Publisher.publish(reply_to, payload) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> Logger.warning("[NATS.Consumer] Reply failed: #{inspect(reason)}")
    end
  end
end
