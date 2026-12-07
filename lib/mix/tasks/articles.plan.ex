defmodule Mix.Tasks.Articles.Plan do
  @shortdoc "Dry-run one 30-minute article fetch batch from blackboard stream snapshots"
  @moduledoc """
  Plans the next article fetch batch from RSS stream snapshots and prints it. Fetches
  no article. With `--resolve`, the batch's picks are HEAD-resolved (paced per host)
  so masked redirects and the duplicates they hide are counted.

      mix articles.plan FILE... [--resolve] [--per-host 5] [--per-batch 60]
                        [--gap-ms 10000] [--title-only host,host]

  Each FILE is the RAW reply of `bridge.nexus.intelligence.blackboard.theory.get`
  for one `rss_<category>_stream` (what `make blackboard THEORY=<id> RAW=1` prints).
  `--sample N` then fetches N of the batch's picks, at most one per host, through the real
  fetch path (robots.txt, one GET, extraction) and prints what each came back as. Nothing is
  stored: no article row, chunk or host streak changes. This is the answer to "how much real
  text would we get" before `ARTICLE_FETCHER` is turned on.

  Run through `make article-plan`.
  """

  use Mix.Task

  alias BotArmyInternalDocs.Articles.{BatchPlanner, BoardSource, Http, PageFetch, RedirectResolver}

  @switches [
    sample: :integer,
    resolve: :boolean,
    per_host: :integer,
    per_batch: :integer,
    gap_ms: :integer,
    title_only: :string
  ]

  @impl true
  def run(argv) do
    {opts, files, _} = OptionParser.parse(argv, strict: @switches)
    if files == [], do: Mix.raise("give at least one stream snapshot file")

    plan_opts =
      [
        per_host: opts[:per_host],
        per_batch: opts[:per_batch],
        title_only: split(opts[:title_only])
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    streams = Enum.map(files, &read_stream/1)
    candidates = Enum.flat_map(streams, fn {_id, c} -> c end)

    for {id, c} <- streams, do: Mix.shell().info("#{id}: #{length(c)} article rows")

    plan = BatchPlanner.plan(candidates, MapSet.new(), plan_opts)
    report(plan, plan_opts)

    if opts[:sample], do: sample_report(plan, opts[:sample])

    if opts[:resolve] do
      Application.ensure_all_started(:hackney)
      resolve_opts = if opts[:gap_ms], do: [gap_ms: opts[:gap_ms]], else: []
      resolve_report(plan, resolve_opts)
    end
  end

  defp read_stream(file) do
    body = File.read!(file)
    start = :binary.match(body, "{") |> elem(0)
    decoded = body |> binary_part(start, byte_size(body) - start) |> Jason.decode!()
    candidates = BoardSource.candidates(decoded)
    {(List.first(candidates) || %{})[:stream] || Path.basename(file), candidates}
  end

  defp report(plan, opts) do
    hosts = Map.new(plan.hosts)
    batches = BatchPlanner.batches_to_drain(hosts, opts)

    Mix.shell().info("""

    == Batch plan (no alias table yet: every distinct URL counts as unseen) ==
      rows in              #{plan.raw}
      invalid URL          #{plan.invalid}
      repeat rows          #{plan.repeat_rows}   (same URL after normalising, dropped without a request)
      already seen         #{plan.already_seen}
      title-only hosts     #{plan.title_only}
      distinct unseen      #{plan.fresh}
      this batch fetches   #{length(plan.picks)} across #{plan.picks |> Enum.uniq_by(&host/1) |> length()} hosts
      carried forward      #{length(plan.carry)}
      batches to drain     #{batches}  (~#{Float.round(batches * 0.5, 1)} h at one batch per 30 min)

    Busiest hosts (unseen URLs):
    #{plan.hosts |> Enum.take(10) |> Enum.map_join("\n", fn {h, n} -> "  #{String.pad_leading(to_string(n), 5)}  #{h}" end)}

    This batch, per host:
    #{plan.picks |> Enum.frequencies_by(&host/1) |> Enum.sort_by(&(-elem(&1, 1))) |> Enum.take(15) |> Enum.map_join("\n", fn {h, n} -> "  #{n}  #{h}" end)}
    """)
  end

  defp sample_report(plan, n) do
    Application.ensure_all_started(:hackney)
    Http.ensure_cache()

    picks = plan.picks |> Enum.uniq_by(&host/1) |> Enum.take(n)
    Mix.shell().info("Fetching #{length(picks)} pages, one per host (robots.txt, one GET each)…")
    deps = %{get: &Http.get/1, robots: &Http.robots/1}

    rows =
      picks
      |> Task.async_stream(fn pick -> {pick, PageFetch.fetch(pick.url, deps)} end,
        max_concurrency: 4,
        timeout: 60_000,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.zip(picks)
      |> Enum.map(fn
        {{:ok, row}, _pick} -> row
        {{:exit, reason}, pick} -> {pick, {:error, {:task, reason}}}
      end)

    kinds = rows |> Enum.map(fn {_pick, outcome} -> elem(outcome, 0) end) |> Enum.frequencies()
    texts = for {_pick, {:fetched, page}} <- rows, do: String.length(page.text)

    Mix.shell().info("""

    == Fetch sample ==
    #{kinds |> Enum.sort() |> Enum.map_join("\n", fn {k, v} -> "  #{String.pad_trailing(to_string(k), 12)} #{v}" end)}
      full articles: median #{median(texts)} chars, shortest #{Enum.min(texts, fn -> 0 end)}, longest #{Enum.max(texts, fn -> 0 end)}
      canonical URL differs from the fetched one: #{Enum.count(rows, &canonical_differs?/1)}

    #{Enum.map_join(rows, "\n", &sample_line/1)}
    """)
  end

  defp canonical_differs?({_pick, {:fetched, %{canonical: c, final_url: f}}}), do: is_binary(c) and c != f
  defp canonical_differs?(_row), do: false

  defp sample_line({pick, {:fetched, page}}),
    do: "  fetched    #{String.pad_leading(to_string(String.length(page.text)), 6)}c #{page.paragraphs}b  #{host(pick)}  #{clip(page.title)}"

  defp sample_line({pick, {:partial, reason, _page}}), do: "  partial                  #{host(pick)}  #{clip(reason)}"
  defp sample_line({pick, {:title_only, reason}}), do: "  title_only               #{host(pick)}  #{clip(reason)}"
  defp sample_line({pick, {kind, reason}}), do: "  #{String.pad_trailing(to_string(kind), 10)}               #{host(pick)}  #{clip(inspect(reason))}"

  defp clip(nil), do: ""
  defp clip(text), do: text |> to_string() |> String.slice(0, 70)

  defp median([]), do: 0

  defp median(list) do
    sorted = Enum.sort(list)
    Enum.at(sorted, div(length(sorted), 2))
  end

  defp resolve_report(plan, opts) do
    urls = Enum.map(plan.picks, & &1.url)
    Mix.shell().info("Resolving #{length(urls)} picks with HEAD (paced per host)…")
    results = RedirectResolver.resolve_all(urls, opts)
    known = MapSet.new(plan.picks ++ plan.carry, & &1.url)

    masked =
      for r <- results,
          r.final != r.url,
          MapSet.member?(known, r.final) or
            Enum.any?(results, &(&1.url != r.url and &1.final == r.final)),
          do: r

    Mix.shell().info("""

    == Redirect resolution ==
    #{results |> Enum.frequencies_by(& &1.outcome) |> Enum.map_join("\n", fn {k, v} -> "  #{String.pad_trailing(to_string(k), 14)} #{v}" end)}
      masked duplicates #{length(masked)}  (a redirect landed on a URL already in the batch or queue)

    Redirected:
    #{results |> Enum.filter(&(&1.outcome == :redirected)) |> Enum.take(15) |> Enum.map_join("\n", fn r -> "  #{r.url}\n    -> #{r.final}" end)}

    Errors / refused:
    #{results |> Enum.filter(&(&1.outcome in [:error, :head_refused, :too_many_hops])) |> Enum.take(15) |> Enum.map_join("\n", fn r -> "  #{r.outcome} #{r.status || inspect(r.error)}  #{r.url}" end)}
    """)
  end

  defp host(%{url: url}), do: URI.parse(url).host

  defp split(nil), do: nil
  defp split(s), do: s |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
end
