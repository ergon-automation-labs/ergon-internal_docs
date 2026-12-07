defmodule BotArmyInternalDocs.Articles.Store do
  @moduledoc """
  The article tables: articles, every URL spelling they were seen under (aliases),
  and per-host state.

  The alias table is the dedupe: a URL in it, in any spelling, is never planned
  or requested again.
  """

  import Ecto.Query

  alias BotArmyInternalDocs.Articles.{Alias, Article, Host, UrlNorm}
  alias BotArmyInternalDocs.Repo

  @doc "The subset of `urls` already known as an alias of some article."
  @spec known_urls([String.t()]) :: MapSet.t(String.t())
  def known_urls([]), do: MapSet.new()

  def known_urls(urls) do
    urls
    |> Enum.uniq()
    |> Enum.chunk_every(1_000)
    |> Enum.flat_map(fn chunk ->
      Repo.all(from(a in Alias, where: a.url in ^chunk, select: a.url))
    end)
    |> MapSet.new()
  end

  @spec title_only_hosts() :: [String.t()]
  def title_only_hosts do
    Repo.all(from(h in Host, where: h.title_only, select: h.host))
  end

  @doc "Mark hosts title-only (never fetched). Already-marked hosts keep their original reason."
  @spec mark_title_only([String.t()], String.t()) :: :ok
  def mark_title_only(hosts, reason) do
    now = DateTime.utc_now()

    rows =
      for h <- hosts,
          do: %{
            host: h,
            title_only: true,
            title_only_reason: reason,
            partial_streak: 0,
            inserted_at: now,
            updated_at: now
          }

    Repo.insert_all(Host, rows,
      on_conflict:
        from(h in Host,
          where: not h.title_only,
          update: [set: [title_only: true, title_only_reason: ^reason, updated_at: ^now]]
        ),
      conflict_target: :host
    )

    :ok
  end

  @spec touch_hosts([String.t()], DateTime.t()) :: :ok
  def touch_hosts([], _at), do: :ok

  def touch_hosts(hosts, at) do
    rows =
      for h <- Enum.uniq(hosts),
          do: %{host: h, last_request_at: at, inserted_at: at, updated_at: at}

    Repo.insert_all(Host, rows,
      on_conflict: [set: [last_request_at: at, updated_at: at]],
      conflict_target: :host
    )

    :ok
  end

  @doc """
  Record one planned article and every spelling it was seen under.

  `candidate` is a planner pick (`url` normalised, plus `title`, `description`,
  `stream`, `at`); `resolution` is a `RedirectResolver` result or nil when it was
  not resolved. The article is keyed by where it ended up. If that article already
  exists — a redirect landed on something we have — only the new aliases are added
  and the answer is `{:alias_of, id}`.
  """
  @spec record(map(), map() | nil, keyword()) ::
          {:new, String.t()} | {:alias_of, String.t()} | {:error, term()}
  def record(candidate, resolution, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    final = final_url(candidate, resolution)
    id = UrlNorm.article_id(final)

    spellings =
      [{candidate.url, "feed"}] ++
        Enum.map((resolution && resolution.hops) || [], &{&1, "hop"}) ++ [{final, "final"}]

    Repo.transaction(fn ->
      existing = existing_article(id, final)

      outcome =
        case existing do
          nil ->
            Repo.insert!(%Article{
              id: id,
              url: final,
              host: UrlNorm.host(final),
              stream: candidate[:stream],
              title: candidate[:title],
              description: candidate[:description],
              status: "queued",
              first_seen_at: now
            })

            {:new, id}

          existing_id ->
            {:alias_of, existing_id}
        end

      add_aliases(spellings, elem(outcome, 1), now)
      outcome
    end)
    |> case do
      {:ok, outcome} -> outcome
      {:error, reason} -> {:error, reason}
    end
  end

  @max_attempts 3
  @partial_streak_limit 5

  @doc "Failed fetches before an article is given up on."
  def max_attempts, do: @max_attempts

  @doc "Consecutive paywall-looking pages from one host before it is marked title-only."
  def partial_streak_limit, do: @partial_streak_limit

  @doc """
  The next articles to fetch: queued, under #{@max_attempts} failed attempts, on a host that is not
  title-only and was not asked for anything within `gap_ms` of `now`. Newest first, at most
  `per_host` per host and `limit` in all, taken round-robin so one site cannot fill the run.
  """
  @spec next_queued(pos_integer(), pos_integer(), non_neg_integer(), DateTime.t()) :: [Article.t()]
  def next_queued(limit, per_host, gap_ms, now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -gap_ms, :millisecond)

    blocked =
      Repo.all(
        from(h in Host,
          where: h.title_only or (not is_nil(h.last_request_at) and h.last_request_at > ^cutoff),
          select: h.host
        )
      )

    from(a in Article,
      where: a.status == "queued" and a.fetch_attempts < @max_attempts and a.host not in ^blocked,
      order_by: [desc: a.first_seen_at],
      limit: 500
    )
    |> Repo.all()
    |> Enum.group_by(& &1.host)
    |> Enum.sort_by(fn {_host, [newest | _]} -> newest.first_seen_at end, {:desc, DateTime})
    |> Enum.map(fn {_host, articles} -> Enum.take(articles, per_host) end)
    |> round_robin()
    |> Enum.take(limit)
  end

  defp round_robin(lanes) do
    lanes
    |> Stream.unfold(fn
      [] -> nil
      ls -> {Enum.map(ls, &hd/1), ls |> Enum.map(&tl/1) |> Enum.reject(&(&1 == []))}
    end)
    |> Enum.flat_map(& &1)
  end

  @doc "Update one article's fields."
  @spec mark(String.t(), map()) :: :ok | {:error, term()}
  def mark(article_id, attrs) do
    case Repo.update_all(from(a in Article, where: a.id == ^article_id), set: Map.to_list(Map.put(attrs, :updated_at, DateTime.utc_now()))) do
      {1, _} -> :ok
      {0, _} -> {:error, :not_found}
    end
  end

  @doc "Count one failed fetch; the article is given up on at #{@max_attempts}."
  @spec record_failure(String.t(), term()) :: :queued | :failed
  def record_failure(article_id, reason) do
    {1, [attempts]} =
      Repo.update_all(
        from(a in Article, where: a.id == ^article_id, select: a.fetch_attempts),
        inc: [fetch_attempts: 1],
        set: [last_error: inspect(reason), updated_at: DateTime.utc_now()]
      )

    if attempts >= @max_attempts do
      :ok = mark(article_id, %{status: "failed"})
      :failed
    else
      :queued
    end
  end

  @doc """
  What a fetch told us about its host. A page that came back as a teaser extends the host's
  partial streak; a full article resets it. At #{@partial_streak_limit} in a row the host is marked
  title-only and is never fetched again. A failed request says nothing about paywalls and is not
  reported here.
  """
  @spec record_host_result(String.t(), :fetched | :partial) :: :ok | {:title_only, pos_integer()}
  def record_host_result(host, :fetched) do
    upsert_host(host, partial_streak: 0)
    :ok
  end

  def record_host_result(host, :partial) do
    now = DateTime.utc_now()

    {1, [streak]} =
      Repo.insert_all(
        Host,
        [%{host: host, title_only: false, partial_streak: 1, inserted_at: now, updated_at: now}],
        on_conflict: [inc: [partial_streak: 1], set: [updated_at: now]],
        conflict_target: :host,
        returning: [:partial_streak]
      )
      |> then(fn {n, rows} -> {n, Enum.map(rows, & &1.partial_streak)} end)

    if streak >= @partial_streak_limit do
      mark_title_only([host], "#{streak} pages in a row came back as teasers or walls, #{Date.utc_today()}")
      {:title_only, streak}
    else
      :ok
    end
  end

  defp upsert_host(host, fields) do
    now = DateTime.utc_now()
    row = Map.merge(%{host: host, title_only: false, partial_streak: 0, inserted_at: now, updated_at: now}, Map.new(fields))

    Repo.insert_all(Host, [row],
      on_conflict: [set: Keyword.put(fields, :updated_at, now)],
      conflict_target: :host
    )
  end

  @doc "The article that owns `url` as an alias, if any."
  @spec alias_owner(String.t()) :: String.t() | nil
  def alias_owner(url), do: Repo.one(from(a in Alias, where: a.url == ^url, select: a.article_id))

  @doc "Another fetched article with the same content hash, if any."
  @spec find_duplicate(String.t(), String.t()) :: String.t() | nil
  def find_duplicate(content_hash, except_id) do
    Repo.one(
      from(a in Article,
        where: a.content_hash == ^content_hash and a.id != ^except_id and is_nil(a.duplicate_of),
        order_by: [asc: a.first_seen_at],
        limit: 1,
        select: a.id
      )
    )
  end

  @doc "Add alias spellings for an article. A URL already owned by any article is left alone."
  @spec alias_article(String.t(), [{String.t(), String.t()}], DateTime.t()) :: :ok
  def alias_article(article_id, spellings, now \\ DateTime.utc_now()) do
    rows =
      spellings
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.map(fn {url, kind} -> %{url: url, article_id: article_id, kind: kind, inserted_at: now} end)

    Repo.insert_all(Alias, rows, on_conflict: :nothing, conflict_target: :url)
    :ok
  end

  @spec counts() :: %{String.t() => non_neg_integer()}
  def counts do
    Repo.all(from(a in Article, group_by: a.status, select: {a.status, count(a.id)}))
    |> Map.new()
  end

  defp final_url(_candidate, %{final: final}) when is_binary(final), do: final
  defp final_url(candidate, _), do: candidate.url

  defp existing_article(id, final) do
    Repo.one(from(a in Article, where: a.id == ^id, select: a.id)) ||
      Repo.one(from(a in Alias, where: a.url == ^final, select: a.article_id))
  end

  defp add_aliases(spellings, article_id, now) do
    rows =
      spellings
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.map(fn {url, kind} ->
        %{url: url, article_id: article_id, kind: kind, inserted_at: now}
      end)

    Repo.insert_all(Alias, rows, on_conflict: :nothing, conflict_target: :url)
  end
end
