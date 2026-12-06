defmodule BotArmyInternalDocs.Articles.BatchPlanner do
  @moduledoc """
  Plans one 30-minute fetch batch. Pure: no network, no store.

  Input is candidate URLs (raw, as a feed posted them, newest first wins) and the
  set of URL spellings already known to be an article (the alias table). Output is
  what the batch would fetch, what it dropped without a request, and what it carries
  to the next batch.

  Pacing rules: at most `:per_host` picks per host and `:per_batch` in all, taken
  round-robin across hosts so one prolific site cannot fill a batch, newest first
  within a host. Hosts in `:title_only` are never fetched.
  """

  alias BotArmyInternalDocs.Articles.UrlNorm

  @defaults [per_host: 5, per_batch: 60, title_only: MapSet.new()]

  @type candidate :: %{url: String.t(), at: String.t() | nil}

  @spec plan([candidate()], MapSet.t(String.t()), keyword()) :: map()
  def plan(candidates, seen, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    title_only = MapSet.new(opts[:title_only])

    {normalized, invalid} =
      Enum.reduce(candidates, {[], 0}, fn c, {acc, bad} ->
        case UrlNorm.normalize(c.url) do
          {:ok, url} -> {[%{c | url: url} | acc], bad}
          :error -> {acc, bad + 1}
        end
      end)

    newest_first = Enum.sort_by(normalized, &(&1.at || ""), :desc)
    distinct = Enum.uniq_by(newest_first, & &1.url)
    {already_seen, fresh} = Enum.split_with(distinct, &MapSet.member?(seen, &1.url))

    {skipped_title_only, fetchable} =
      Enum.split_with(fresh, &MapSet.member?(title_only, UrlNorm.host(&1.url)))

    by_host = Enum.group_by(fetchable, &UrlNorm.host(&1.url))
    picks = round_robin(by_host, opts[:per_host], opts[:per_batch])
    picked = MapSet.new(picks, & &1.url)

    %{
      raw: length(candidates),
      invalid: invalid,
      repeat_rows: length(normalized) - length(distinct),
      already_seen: length(already_seen),
      title_only: length(skipped_title_only),
      fresh: length(fresh),
      picks: picks,
      carry: Enum.reject(fetchable, &MapSet.member?(picked, &1.url)),
      hosts: by_host |> Enum.map(fn {h, l} -> {h, length(l)} end) |> Enum.sort_by(&(-elem(&1, 1)))
    }
  end

  @doc "Batches needed to drain the given host counts (host => count) at the configured caps."
  @spec batches_to_drain(%{String.t() => non_neg_integer()}, keyword()) :: non_neg_integer()
  def batches_to_drain(hosts, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    drain(Map.reject(hosts, fn {_h, c} -> c <= 0 end), opts[:per_host], opts[:per_batch], 0)
  end

  defp drain(hosts, _per_host, _per_batch, n) when map_size(hosts) == 0, do: n

  defp drain(hosts, per_host, per_batch, n) do
    lanes = for {h, c} <- Enum.sort(hosts), do: List.duplicate(h, min(c, per_host))
    taken = lanes |> interleave() |> Enum.take(per_batch) |> Enum.frequencies()

    hosts
    |> Map.new(fn {h, c} -> {h, c - Map.get(taken, h, 0)} end)
    |> Map.reject(fn {_h, c} -> c <= 0 end)
    |> drain(per_host, per_batch, n + 1)
  end

  # Lanes are ordered by their newest item, then host, so the freshest site leads each round.
  defp round_robin(by_host, per_host, per_batch) do
    by_host
    |> Enum.sort_by(fn {h, [first | _]} -> {first.at || "", h} end, fn {a1, h1}, {a2, h2} ->
      a1 > a2 or (a1 == a2 and h1 <= h2)
    end)
    |> Enum.map(fn {_h, l} -> Enum.take(l, per_host) end)
    |> interleave()
    |> Enum.take(per_batch)
  end

  defp interleave(lanes) do
    lanes
    |> Enum.reject(&(&1 == []))
    |> Stream.unfold(fn
      [] -> nil
      ls -> {Enum.map(ls, &hd/1), ls |> Enum.map(&tl/1) |> Enum.reject(&(&1 == []))}
    end)
    |> Enum.flat_map(& &1)
  end
end
