defmodule BotArmyInternalDocs.Articles.Fetcher do
  @moduledoc """
  Fetches the articles the batcher queued, a few at a time.

  Each run takes at most `:limit` queued articles, at most `:per_host` from any one site,
  skipping title-only hosts and hosts asked for anything within `:gap_ms`. Hosts run side by
  side; one host's articles run one after another, `:gap_ms` apart (a robots.txt Crawl-delay
  longer than that wins).

  What happens to each outcome (see `PageFetch`):

    * `fetched` — if the page's canonical URL, or its text, belongs to an article we already
      hold, this one is marked `duplicate_of` it and its URL becomes an alias. Otherwise the
      text is chunked (heading, size-bounded) into the `articles` source, which embeds it, and
      the article is marked `fetched`.
    * `partial` — marked `partial`, nothing chunked; five in a row from one host makes the host
      title-only and it is never fetched again.
    * `title_only` (robots.txt) — marked `title_only`.
    * `failed` / `error` — counted; given up on at three.
    * `retry_later` — left queued, not counted.

  Off unless `ARTICLE_FETCHER=1`: it makes real requests to third-party sites. A raising run is
  logged and never costs the clock.
  """

  use GenServer
  require Logger

  alias BotArmyInternalDocs.Articles.{Http, PageFetch, Store}

  @interval :timer.minutes(5)
  @first_tick :timer.minutes(3)
  @defaults [limit: 12, per_host: 2, gap_ms: 10_000, concurrency: 4]
  @tenant "00000000-0000-0000-0000-000000000001"
  @source_location "articles://rss"

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Run one pass now, asynchronously."
  def trigger_now, do: GenServer.cast(__MODULE__, :run)

  @doc "The last pass's summary."
  def last, do: GenServer.call(__MODULE__, :last)

  @spec enabled?(String.t() | nil) :: boolean()
  def enabled?(value), do: value in ["1", "true"]

  @impl true
  def init(opts) do
    Http.ensure_cache()
    Process.send_after(self(), :run, Keyword.get(opts, :first_tick, @first_tick))

    {:ok,
     %{
       interval: Keyword.get(opts, :interval, @interval),
       deps: Keyword.get(opts, :deps, %{}),
       last: nil
     }}
  end

  @impl true
  def handle_info(:run, state) do
    state = safe_run(state)
    Process.send_after(self(), :run, state.interval)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:run, state), do: {:noreply, safe_run(state)}

  @impl true
  def handle_call(:last, _from, state), do: {:reply, state.last, state}

  defp safe_run(state) do
    %{state | last: run_once(state.deps)}
  rescue
    e ->
      Logger.error(
        "[ArticleFetcher] pass raised: #{Exception.message(e)} — next tick still armed"
      )

      state
  end

  @doc """
  One pass. `deps` overrides `:store`, `:get`, `:robots`, `:chunk`, `:source_id`, `:sleep`, `:now`
  and the `limit` / `per_host` / `gap_ms` / `concurrency` numbers. Returns the summary it logs.
  """
  @spec run_once(map()) :: map()
  def run_once(deps \\ %{}) do
    cfg = Keyword.merge(@defaults, Map.get(deps, :config, []))
    deps = with_defaults(deps)
    now = Map.get(deps, :now, DateTime.utc_now())

    picks = deps.store.next_queued(cfg[:limit], cfg[:per_host], cfg[:gap_ms], now)

    tags =
      picks
      |> Enum.group_by(& &1.host)
      |> Task.async_stream(fn {host, articles} -> fetch_host(host, articles, deps, cfg) end,
        max_concurrency: cfg[:concurrency],
        timeout: :infinity,
        ordered: false
      )
      |> Enum.flat_map(fn {:ok, tags} -> tags end)

    summary =
      tags
      |> Enum.frequencies()
      |> Map.merge(%{picked: length(picks), at: now})

    Logger.info("[ArticleFetcher] #{summary_line(summary)}")
    summary
  end

  defp with_defaults(deps) do
    deps
    |> Map.put_new(:store, Store)
    |> Map.put_new(:get, &Http.get/1)
    |> Map.put_new(:robots, &Http.robots/1)
    |> Map.put_new(:chunk, &chunk/2)
    |> Map.put_new(:source_id, &source_id/0)
    |> Map.put_new(:sleep, &Process.sleep/1)
  end

  defp fetch_host(host, articles, deps, cfg) do
    articles
    |> Enum.with_index()
    |> Enum.map(fn {article, i} ->
      if i > 0, do: deps.sleep.(gap_for(host, deps, cfg))
      tag = fetch_article(article, deps)
      tag
    end)
    |> tap(fn _ -> deps.store.touch_hosts([host], DateTime.utc_now()) end)
  end

  # A Crawl-delay in robots.txt longer than our own gap wins.
  defp gap_for(host, deps, cfg) do
    case deps.robots.(host) do
      {:ok, %{crawl_delay: seconds}} when is_number(seconds) ->
        max(cfg[:gap_ms], trunc(seconds * 1000))

      _ ->
        cfg[:gap_ms]
    end
  end

  defp fetch_article(article, deps) do
    article.url |> PageFetch.fetch(deps) |> apply_outcome(article, deps)
  end

  defp apply_outcome({:fetched, page}, article, deps) do
    store = deps.store
    store.record_host_result(article.host, :fetched)

    with nil <- duplicate_by_canonical(page, article, store),
         nil <- duplicate_by_content(page, article, store) do
      keep(page, article, deps)
    else
      owner ->
        store.mark(article.id, %{
          status: "fetched",
          duplicate_of: owner,
          content_hash: page.content_hash,
          fetched_at: DateTime.utc_now()
        })

        store.alias_article(owner, [{article.url, "duplicate"}])
        :duplicate
    end
  end

  defp apply_outcome({:partial, reason, page}, article, deps) do
    deps.store.mark(article.id, %{
      status: "partial",
      last_error: reason,
      fetched_at: DateTime.utc_now(),
      content_hash: page && page.content_hash
    })

    deps.store.record_host_result(article.host, :partial) |> host_note(article.host)
    :partial
  end

  defp apply_outcome({:title_only, reason}, article, deps) do
    deps.store.mark(article.id, %{status: "title_only", last_error: reason})
    :title_only
  end

  defp apply_outcome({:failed, reason}, article, deps) do
    deps.store.mark(article.id, %{status: "failed", last_error: inspect(reason)})
    :failed
  end

  defp apply_outcome({:error, reason}, article, deps) do
    case deps.store.record_failure(article.id, reason) do
      :failed -> :failed
      :queued -> :error
    end
  end

  defp apply_outcome({:retry_later, _reason}, _article, _deps), do: :retry_later

  defp host_note({:title_only, streak}, host) do
    Logger.warning("[ArticleFetcher] #{host} is now title-only: #{streak} teasers in a row")
  end

  defp host_note(_other, _host), do: :ok

  # The page says it lives somewhere else, and we already hold that article.
  defp duplicate_by_canonical(%{canonical: canonical}, article, store)
       when is_binary(canonical) do
    case store.alias_owner(canonical) do
      owner when is_binary(owner) and owner != article.id -> owner
      _ -> nil
    end
  end

  defp duplicate_by_canonical(_page, _article, _store), do: nil

  defp duplicate_by_content(page, article, store),
    do: store.find_duplicate(page.content_hash, article.id)

  defp keep(page, article, deps) do
    title = page.title || article.title || article.url
    source_id = deps.source_id.()

    chunks =
      deps.chunk.(
        %{content: "# #{title}\n\n#{page.text}", path: article.url, name: title},
        source_id
      )

    aliases =
      [{page.final_url, "final"}, {page.canonical, "canonical"}]
      |> Enum.filter(fn {url, _} -> is_binary(url) and url != article.url end)

    deps.store.alias_article(article.id, aliases)

    deps.store.mark(article.id, %{
      status: "fetched",
      title: title,
      content_hash: page.content_hash,
      fetched_at: DateTime.utc_now(),
      last_error: nil
    })

    if chunks == 0, do: :empty, else: :fetched
  end

  # Chunker.chunk_document/2 returns the new chunks (those already stored come back as []).
  defp chunk(doc, source_id) do
    doc |> BotArmyInternalDocs.Ingestion.Chunker.chunk_document(source_id) |> length()
  end

  @doc """
  The `articles` doc source the chunks belong to, created on first use. Disabled, so the
  poller never tries to fetch it as a document source, and categorised `articles`.
  """
  @spec source_id() :: String.t()
  def source_id do
    alias BotArmyInternalDocs.Stores.DocSourceStore

    case DocSourceStore.get_by_location(@source_location) do
      {:ok, %{id: id}} ->
        id

      {:error, :not_found} ->
        {:ok, %{id: id}} =
          DocSourceStore.create(%{
            source_type: "web_url",
            location: @source_location,
            name: "RSS articles",
            category: "articles",
            enabled: false,
            tenant_id: @tenant
          })

        id
    end
  end

  defp summary_line(s) do
    counts =
      [:fetched, :duplicate, :empty, :partial, :title_only, :failed, :error, :retry_later]
      |> Enum.map_join(" ", &"#{&1}=#{Map.get(s, &1, 0)}")

    "picked=#{s.picked} #{counts}"
  end
end
