defmodule BotArmyInternalDocs.Articles.Batcher do
  @moduledoc """
  Every 30 minutes: read the RSS streams, plan one batch, resolve the picks'
  redirects, record each article and every spelling it was seen under.

  This step makes no GET. Its only requests are the redirect resolver's HEADs,
  paced per host. The fetch step reads `articles` where `status = 'queued'`.

  Off unless `ARTICLE_BATCHER=1`, so deploying the code does not start asking
  third-party sites anything. A raising batch is logged and never costs the clock.
  """

  use GenServer
  require Logger

  alias BotArmyInternalDocs.Articles.{BatchPlanner, BoardSource, RedirectResolver, Store}

  @interval :timer.minutes(30)
  @first_tick :timer.minutes(2)
  @streams ~w(rss_ai_stream rss_macro_stream rss_engineering_stream rss_local_stream rss_gaming_stream)
  @title_only [{"www.bloomberg.com", "paywalled: 838 of 1,884 distinct backlog URLs, 2026-12-06"}]

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Run one batch now, asynchronously."
  def trigger_now, do: GenServer.cast(__MODULE__, :run)

  @doc "The last batch's summary."
  def last, do: GenServer.call(__MODULE__, :last)

  @spec enabled?(String.t() | nil) :: boolean()
  def enabled?(value), do: value in ["1", "true"]

  @impl true
  def init(opts) do
    deps = Keyword.get(opts, :deps, %{})
    Process.send_after(self(), :run, Keyword.get(opts, :first_tick, @first_tick))

    {:ok,
     %{interval: Keyword.get(opts, :interval, @interval), deps: deps, last: nil, seeded: false}}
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
    state = seed(state)

    try do
      %{state | last: run_batch(state.deps)}
    rescue
      e ->
        Logger.error(
          "[ArticleBatcher] batch raised: #{Exception.message(e)} — next tick still armed"
        )

        state
    end
  end

  defp seed(%{seeded: true} = state), do: state

  defp seed(state) do
    store = Map.get(state.deps, :store, Store)
    for {host, reason} <- @title_only, do: store.mark_title_only([host], reason)
    %{state | seeded: true}
  rescue
    e ->
      Logger.error("[ArticleBatcher] seeding title-only hosts raised: #{Exception.message(e)}")
      state
  end

  @doc """
  One batch. `deps` overrides `:source` (streams -> {candidates, failed}),
  `:resolve` (urls -> results), `:store`, `:streams`, `:plan_opts`, `:now`.
  Returns the summary it logs.
  """
  @spec run_batch(map()) :: map()
  def run_batch(deps \\ %{}) do
    source = Map.get(deps, :source, &BoardSource.fetch/1)
    resolve = Map.get(deps, :resolve, &RedirectResolver.resolve_all/1)
    store = Map.get(deps, :store, Store)
    now = Map.get(deps, :now, DateTime.utc_now())

    {candidates, failed} = source.(Map.get(deps, :streams, @streams))
    seen = candidates |> normalized_urls() |> store.known_urls()
    plan_opts = Keyword.put(Map.get(deps, :plan_opts, []), :title_only, store.title_only_hosts())
    plan = BatchPlanner.plan(candidates, seen, plan_opts)

    results = plan.picks |> Enum.map(& &1.url) |> resolve.()
    by_url = Map.new(results, &{&1.url, &1})

    store.touch_hosts(Enum.map(plan.picks, &URI.parse(&1.url).host), now)

    recorded =
      Enum.map(plan.picks, fn pick -> store.record(pick, Map.get(by_url, pick.url), now: now) end)

    summary = %{
      at: now,
      streams_failed: Enum.map(failed, &elem(&1, 0)),
      rows: plan.raw,
      repeat_rows: plan.repeat_rows,
      already_seen: plan.already_seen,
      title_only: plan.title_only,
      picked: length(plan.picks),
      new: Enum.count(recorded, &match?({:new, _}, &1)),
      alias_of_existing: Enum.count(recorded, &match?({:alias_of, _}, &1)),
      errors: Enum.count(recorded, &match?({:error, _}, &1)),
      redirected: Enum.count(results, &(&1.outcome == :redirected)),
      carried: length(plan.carry)
    }

    Logger.info("[ArticleBatcher] #{summary_line(summary)}")
    summary
  end

  defp normalized_urls(candidates) do
    for c <- candidates,
        {:ok, url} <- [BotArmyInternalDocs.Articles.UrlNorm.normalize(c.url)],
        do: url
  end

  defp summary_line(s) do
    "rows=#{s.rows} repeat=#{s.repeat_rows} seen=#{s.already_seen} title_only=#{s.title_only} " <>
      "picked=#{s.picked} new=#{s.new} alias_of_existing=#{s.alias_of_existing} " <>
      "redirected=#{s.redirected} errors=#{s.errors} carried=#{s.carried}" <>
      if(s.streams_failed == [],
        do: "",
        else: " streams_failed=#{Enum.join(s.streams_failed, ",")}"
      )
  end
end
