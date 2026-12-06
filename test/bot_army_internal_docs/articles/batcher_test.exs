defmodule BotArmyInternalDocs.Articles.BatcherTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyInternalDocs.Articles.{Batcher, BoardSource}

  defmodule FakeStore do
    def known_urls(urls) do
      send(self(), {:known_urls, urls})
      Process.get(:seen, MapSet.new())
    end

    def title_only_hosts, do: Process.get(:title_only, [])
    def touch_hosts(hosts, _at), do: send(self(), {:touched, Enum.sort(Enum.uniq(hosts))})
    def mark_title_only(hosts, reason), do: send(self(), {:title_only, hosts, reason})

    def record(pick, resolution, _opts) do
      send(self(), {:recorded, pick.url, resolution && resolution.final})
      Process.get({:record, pick.url}, {:new, "rss-" <> pick.url})
    end
  end

  defp c(url, extra \\ %{}),
    do:
      Map.merge(
        %{
          url: url,
          at: "2026-12-06T00:00:00Z",
          stream: "rss_ai_stream",
          title: "t",
          description: nil
        },
        extra
      )

  defp ok_resolve(urls), do: Enum.map(urls, &%{url: &1, final: &1, hops: [], outcome: :ok})

  defp deps(candidates, extra \\ %{}) do
    Map.merge(
      %{
        source: fn _streams -> {candidates, []} end,
        resolve: &ok_resolve/1,
        store: FakeStore,
        now: ~U[2026-12-06 16:00:00Z]
      },
      extra
    )
  end

  test "a batch asks the alias table with normalised URLs and records each pick once" do
    s =
      Batcher.run_batch(
        deps([c("http://A.com/1/?utm_source=x"), c("https://a.com/1"), c("https://b.com/2")])
      )

    assert_received {:known_urls, urls}
    assert Enum.sort(Enum.uniq(urls)) == ["https://a.com/1", "https://b.com/2"]
    assert_received {:recorded, "https://a.com/1", "https://a.com/1"}
    assert_received {:recorded, "https://b.com/2", "https://b.com/2"}
    refute_received {:recorded, _, _}
    assert_received {:touched, ["a.com", "b.com"]}

    assert %{rows: 3, repeat_rows: 1, picked: 2, new: 2, carried: 0} = s
  end

  test "seen URLs and title-only hosts are never resolved or recorded" do
    Process.put(:seen, MapSet.new(["https://a.com/1"]))
    Process.put(:title_only, ["www.bloomberg.com"])

    s =
      Batcher.run_batch(
        deps([c("https://a.com/1"), c("https://www.bloomberg.com/x"), c("https://c.com/3")])
      )

    assert_received {:recorded, "https://c.com/3", _}
    refute_received {:recorded, "https://a.com/1", _}
    refute_received {:recorded, "https://www.bloomberg.com/x", _}
    assert %{already_seen: 1, title_only: 1, picked: 1} = s
  end

  test "a redirect onto a known article is counted as an alias, not a new article" do
    Process.put({:record, "https://t.co/x"}, {:alias_of, "rss-existing"})

    resolve = fn urls ->
      Enum.map(urls, fn
        "https://t.co/x" = u ->
          %{url: u, final: "https://a.com/1", hops: ["https://a.com/1"], outcome: :redirected}

        u ->
          %{url: u, final: u, hops: [], outcome: :ok}
      end)
    end

    s = Batcher.run_batch(deps([c("https://t.co/x"), c("https://b.com/2")], %{resolve: resolve}))

    assert_received {:recorded, "https://t.co/x", "https://a.com/1"}
    assert %{new: 1, alias_of_existing: 1, redirected: 1} = s
  end

  test "an unreadable stream is named in the summary, not read as empty" do
    source = fn _ -> {[c("https://a.com/1")], [{"rss_local_stream", :timeout}]} end
    s = Batcher.run_batch(deps([], %{source: source}))
    assert s.streams_failed == ["rss_local_stream"]
    assert s.picked == 1
  end

  test "the per-host cap carries the rest to the next batch" do
    many = for i <- 1..8, do: c("https://big.com/#{i}")
    s = Batcher.run_batch(deps(many, %{plan_opts: [per_host: 5]}))
    assert %{picked: 5, carried: 3} = s
  end

  test "enabled? only on the literal 1 or true" do
    assert Batcher.enabled?("1")
    assert Batcher.enabled?("true")
    refute Batcher.enabled?(nil)
    refute Batcher.enabled?("0")
    refute Batcher.enabled?("yes")
  end

  test "the GenServer runs a batch on trigger, seeds title-only hosts once, survives a raise" do
    parent = self()

    source = fn _ ->
      send(parent, :ran)
      raise "bridge said something odd"
    end

    store = __MODULE__.ForwardingStore
    Process.put(:parent, parent)

    {:ok, pid} =
      GenServer.start_link(Batcher,
        first_tick: 60_000,
        deps: %{source: source, store: store, resolve: &ok_resolve/1}
      )

    :persistent_term.put({store, :parent}, parent)
    GenServer.cast(pid, :run)
    assert_receive :ran, 1_000
    assert_receive {:title_only, ["www.bloomberg.com"], _}, 1_000
    GenServer.cast(pid, :run)
    assert_receive :ran, 1_000
    refute_receive {:title_only, _, _}, 100
    assert Process.alive?(pid)
    GenServer.stop(pid)
  end

  defmodule ForwardingStore do
    def mark_title_only(hosts, reason),
      do: send(:persistent_term.get({__MODULE__, :parent}), {:title_only, hosts, reason})
  end

  describe "BoardSource.candidates/1" do
    test "reads url, title, description and stream from a theory.get reply" do
      reply = %{
        "data" => %{
          "theory" => %{
            "id" => "rss_ai_stream",
            "evidence" => [
              %{
                "source_url" => "https://a.com/1",
                "observed_at" => "2026-12-06T00:00:00Z",
                "metadata" => %{"title" => "T", "description" => "D"}
              },
              %{
                "metadata" => %{"url" => "https://b.com/2"},
                "created_at" => "2026-12-05T00:00:00Z"
              },
              %{"summary" => "no url at all"}
            ]
          }
        }
      }

      assert [
               %{url: "https://a.com/1", stream: "rss_ai_stream", title: "T", description: "D"},
               %{url: "https://b.com/2", at: "2026-12-05T00:00:00Z", description: nil}
             ] = BoardSource.candidates(reply)
    end

    test "a stream is asked for its newest rows only, never the whole stream" do
      assert BoardSource.request_payload("rss_local_stream") ==
               %{"id" => "rss_local_stream", "evidence_limit" => 400}
    end

    test "fetch names the streams it could not read" do
      request = fn
        "ok_stream" -> {:ok, %{"data" => %{"theory" => %{"id" => "ok_stream", "evidence" => []}}}}
        "bad" -> {:error, :timeout}
      end

      assert {[], [{"bad", :timeout}]} = BoardSource.fetch(["ok_stream", "bad"], request: request)
    end
  end
end
