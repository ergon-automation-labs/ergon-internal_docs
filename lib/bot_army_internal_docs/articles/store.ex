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
