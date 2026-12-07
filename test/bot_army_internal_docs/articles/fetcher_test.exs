defmodule BotArmyInternalDocs.Articles.FetcherTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyInternalDocs.Articles.{Fetcher, Http, PageFetch}

  defp para(n),
    do:
      "Paragraph #{n} of the story says something specific enough to be read as prose, " <>
        "with a clause, a number like #{n * 17}, and a full stop at the end."

  defp html(opts \\ []) do
    n = Keyword.get(opts, :paragraphs, 6)
    head = Keyword.get(opts, :head, "")
    seed = Keyword.get(opts, :seed, 0)
    body = Enum.map_join(1..n, "", &"<p>#{para(&1 + seed)}</p>")

    "<html><head><title>A story</title>#{head}</head><body><article>#{body}</article></body></html>"
  end

  defp ok(body, url, headers \\ [{"content-type", "text/html; charset=utf-8"}]),
    do: {:ok, 200, headers, body, url}

  defmodule FakeStore do
    @moduledoc false
    # The fetcher runs each host in a Task, so the fakes find the test process through
    # `$callers`, message it, and read the state the test put in its dictionary.
    defp owner, do: List.last(Process.get(:"$callers") || [self()])

    defp state(key, default \\ nil) do
      {:dictionary, dict} = Process.info(owner(), :dictionary)

      case List.keyfind(dict, key, 0) do
        {^key, value} -> value
        nil -> default
      end
    end

    defp tell(msg), do: send(owner(), msg)

    def next_queued(_limit, _per_host, _gap, _now), do: state(:queue, [])
    def touch_hosts(hosts, _at), do: tell({:touched, hosts})

    def mark(id, attrs) do
      tell({:mark, id, attrs})
      :ok
    end

    def record_host_result(host, kind) do
      tell({:host_result, host, kind})
      state({:streak, host}, :ok)
    end

    def record_failure(id, reason) do
      tell({:failure, id, reason})
      state({:failure_result, id}, :queued)
    end

    def alias_owner(url), do: state({:alias_owner, url})
    def find_duplicate(hash, _id), do: state({:dup, hash})

    def alias_article(id, spellings) do
      tell({:aliases, id, spellings})
      :ok
    end
  end

  defp article(id, url, extra \\ %{}) do
    Map.merge(
      %{id: id, url: url, host: URI.parse(url).host, title: "Feed title", status: "queued"},
      extra
    )
  end

  defp deps(routes, extra \\ %{}) do
    test = self()

    Map.merge(
      %{
        store: FakeStore,
        get: fn url ->
          send(test, {:get, url})
          Map.get(routes, url, ok(html(), url))
        end,
        robots: fn _host -> {:ok, %{rules: [], crawl_delay: nil}} end,
        chunk: fn doc, source_id ->
          send(test, {:chunk, doc, source_id})
          2
        end,
        source_id: fn -> "src-1" end,
        sleep: fn ms -> send(test, {:slept, ms}) end,
        config: [gap_ms: 50]
      },
      extra
    )
  end

  test "a full article is chunked under its title, aliased and marked fetched" do
    Process.put(:queue, [article("a1", "https://a.com/s")])

    head = ~s|<link rel="canonical" href="https://a.com/story/1">|
    routes = %{"https://a.com/s" => ok(html(head: head), "https://a.com/s?ref=x")}

    summary = Fetcher.run_once(deps(routes))

    assert summary.fetched == 1

    assert_received {:chunk, %{content: content, path: "https://a.com/s", name: "A story"},
                     "src-1"}

    assert content =~ "# A story\n\nParagraph 1 of the story"
    assert_received {:aliases, "a1", aliases}
    assert {"https://a.com/story/1", "canonical"} in aliases
    # the served URL normalises to the article's own URL, so it adds nothing
    refute Enum.any?(aliases, fn {_url, kind} -> kind == "final" end)
    assert_received {:mark, "a1", %{status: "fetched", title: "A story", content_hash: hash}}
    assert is_binary(hash) and byte_size(hash) == 64
    assert_received {:host_result, "a.com", :fetched}
  end

  test "a redirect to a different URL records where it landed as an alias" do
    Process.put(:queue, [article("f1", "https://short.example/abc")])
    routes = %{"https://short.example/abc" => ok(html(), "https://news.example.com/long/story/")}

    assert %{fetched: 1} = Fetcher.run_once(deps(routes))
    assert_received {:aliases, "f1", aliases}
    assert {"https://news.example.com/long/story", "final"} in aliases
  end

  test "a page whose canonical URL is an article we hold is a duplicate: nothing chunked" do
    Process.put(:queue, [article("a2", "https://t.example.com/redirected")])
    Process.put({:alias_owner, "https://a.com/story/1"}, "a1")

    head = ~s|<link rel="canonical" href="https://a.com/story/1">|

    routes = %{
      "https://t.example.com/redirected" =>
        ok(html(head: head), "https://t.example.com/redirected")
    }

    assert %{duplicate: 1} = Fetcher.run_once(deps(routes))

    refute_received {:chunk, _, _}
    assert_received {:mark, "a2", %{status: "fetched", duplicate_of: "a1"}}
    assert_received {:aliases, "a1", [{"https://t.example.com/redirected", "duplicate"}]}
  end

  test "the same text under a different URL is a duplicate by content hash" do
    Process.put(:queue, [article("a3", "https://mirror.example.org/copy")])

    {:fetched, page} =
      PageFetch.fetch("https://mirror.example.org/copy", %{
        robots: fn _ -> {:ok, %{rules: [], crawl_delay: nil}} end,
        get: fn url -> ok(html(), url) end
      })

    Process.put({:dup, page.content_hash}, "orig")

    assert %{duplicate: 1} = Fetcher.run_once(deps(%{}))
    assert_received {:mark, "a3", %{duplicate_of: "orig"}}
    refute_received {:chunk, _, _}
  end

  test "a teaser is partial, nothing is chunked, and the host's streak grows" do
    Process.put(:queue, [article("p1", "https://wall.com/x")])
    routes = %{"https://wall.com/x" => ok(html(paragraphs: 2), "https://wall.com/x")}

    assert %{partial: 1} = Fetcher.run_once(deps(routes))

    refute_received {:chunk, _, _}
    assert_received {:mark, "p1", %{status: "partial", last_error: reason}}
    assert reason =~ "not an article"
    assert_received {:host_result, "wall.com", :partial}
  end

  test "a host whose streak just reached the limit is reported, and the run still completes" do
    Process.put(:queue, [article("p2", "https://wall.com/y")])
    Process.put({:streak, "wall.com"}, {:title_only, 5})
    routes = %{"https://wall.com/y" => ok(html(paragraphs: 1), "https://wall.com/y")}

    assert %{partial: 1} = Fetcher.run_once(deps(routes))
  end

  test "robots.txt that disallows the path means title-only, with no GET" do
    Process.put(:queue, [article("r1", "https://closed.com/private/a")])

    robots = fn _ -> {:ok, %{rules: [{:disallow, "/private/"}], crawl_delay: nil}} end

    assert %{title_only: 1} = Fetcher.run_once(deps(%{}, %{robots: robots}))

    refute_received {:get, _}
    assert_received {:mark, "r1", %{status: "title_only", last_error: reason}}
    assert reason =~ "robots.txt disallows /private/a"
  end

  test "robots.txt that cannot be read leaves the article queued and counts nothing" do
    Process.put(:queue, [article("r2", "https://down.com/a")])

    assert %{retry_later: 1} = Fetcher.run_once(deps(%{}, %{robots: fn _ -> :unknown end}))

    refute_received {:get, _}
    refute_received {:mark, _, _}
    refute_received {:failure, _, _}
  end

  test "a video page is never requested" do
    Process.put(:queue, [article("v1", "https://www.youtube.com/watch?v=abc")])

    assert %{partial: 1} = Fetcher.run_once(deps(%{}))

    refute_received {:get, _}
    assert_received {:mark, "v1", %{status: "partial", last_error: reason}}
    assert reason =~ "media_ingestion"
  end

  describe "answers other than a page" do
    defp one(status_or_answer, url \\ "https://x.com/a") do
      Process.put(:queue, [article("x1", url)])
      Fetcher.run_once(deps(%{url => status_or_answer}))
    end

    test "404 and 410 are final" do
      assert %{failed: 1} = one({:ok, 404, [], "", "https://x.com/a"})
      assert_received {:mark, "x1", %{status: "failed"}}
    end

    test "429 and 503 are retried later without counting" do
      assert %{retry_later: 1} = one({:ok, 429, [], "", "https://x.com/a"})
      refute_received {:failure, _, _}
    end

    test "403 is a bot wall: partial, and counts toward the host's streak" do
      assert %{partial: 1} = one({:ok, 403, [], "", "https://x.com/a"})
      assert_received {:host_result, "x.com", :partial}
    end

    test "a 500 or a transport error is a counted failed attempt; the third gives up" do
      assert %{error: 1} = one({:ok, 500, [], "", "https://x.com/a"})
      assert_received {:failure, "x1", {:http, 500}}

      Process.put({:failure_result, "x1"}, :failed)
      assert %{failed: 1} = one({:error, :timeout})
      assert_received {:failure, "x1", :timeout}
    end

    test "a PDF is partial, not parsed" do
      assert %{partial: 1} =
               one(ok("%PDF-1.7", "https://x.com/a", [{"Content-Type", "application/pdf"}]))

      assert_received {:mark, "x1", %{last_error: "not html: application/pdf"}}
    end

    test "an enormous page is partial, not parsed" do
      big = String.duplicate("a", 3_000_001)
      assert %{partial: 1} = one(ok(big, "https://x.com/a"))
      assert_received {:mark, "x1", %{last_error: reason}}
      assert reason =~ "over the 3000000 limit"
    end
  end

  test "one host's articles are spaced by the gap; a robots Crawl-delay longer than it wins" do
    Process.put(:queue, [article("h1", "https://slow.com/1"), article("h2", "https://slow.com/2")])

    Fetcher.run_once(deps(%{}))
    assert_received {:slept, 50}

    Process.put(:queue, [article("h3", "https://slow.com/3"), article("h4", "https://slow.com/4")])

    crawl = fn _ -> {:ok, %{rules: [], crawl_delay: 30}} end
    Fetcher.run_once(deps(%{}, %{robots: crawl}))
    assert_received {:slept, 30_000}
  end

  test "different hosts are not made to wait for each other" do
    Process.put(:queue, [article("d1", "https://one.com/1"), article("d2", "https://two.com/1")])
    Fetcher.run_once(deps(%{}))
    refute_received {:slept, _}
  end

  test "an empty queue is a pass that did nothing" do
    Process.put(:queue, [])
    assert %{picked: 0} = Fetcher.run_once(deps(%{}))
  end

  test "enabled? only on the literal 1 or true" do
    assert Fetcher.enabled?("1")
    assert Fetcher.enabled?("true")
    refute Fetcher.enabled?(nil)
    refute Fetcher.enabled?("0")
    refute Fetcher.enabled?("yes")
  end

  describe "Http.robots/2" do
    setup do
      Http.ensure_cache()
      :ets.delete_all_objects(:article_robots)
      :ok
    end

    test "a readable robots.txt is fetched once and then cached" do
      get = fn url ->
        send(self(), {:robots_get, url})
        {:ok, 200, [], "User-agent: *\nDisallow: /x\n", url}
      end

      assert {:ok, %{rules: [{:disallow, "/x"}]}} = Http.robots("cached.example", get)
      assert {:ok, _} = Http.robots("cached.example", get)
      assert_received {:robots_get, "https://cached.example/robots.txt"}
      refute_received {:robots_get, _}
    end

    test "an unreadable robots.txt is unknown and is not cached" do
      assert Http.robots("broken.example", fn _ -> {:error, :timeout} end) == :unknown

      assert {:ok, %{rules: []}} =
               Http.robots("broken.example", fn url -> {:ok, 404, [], "", url} end)
    end
  end
end
