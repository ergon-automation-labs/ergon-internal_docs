defmodule BotArmyInternalDocs.Articles.RedirectResolverTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyInternalDocs.Articles.RedirectResolver

  defp head(routes) do
    fn url, _timeout ->
      send(self(), {:head, url})
      Map.get(routes, url, {:ok, 200, []})
    end
  end

  test "a 200 is its own final URL, with no hops" do
    r = RedirectResolver.resolve("https://a.com/x", head: head(%{}))
    assert %{outcome: :ok, final: "https://a.com/x", hops: [], status: 200} = r
  end

  test "follows Location one hop at a time, normalising each, relative included" do
    routes = %{
      "https://t.co/abc" => {:ok, 301, [{"Location", "https://news.example.com/s?utm_source=t"}]},
      "https://news.example.com/s" => {:ok, 302, [{"location", "/story/42/"}]}
    }

    r = RedirectResolver.resolve("https://t.co/abc", head: head(routes))

    assert r.outcome == :redirected
    assert r.final == "https://news.example.com/story/42"
    assert r.hops == ["https://news.example.com/s", "https://news.example.com/story/42"]
    assert_received {:head, "https://t.co/abc"}
    assert_received {:head, "https://news.example.com/s"}
    assert_received {:head, "https://news.example.com/story/42"}
  end

  test "a redirect loop stops at max_hops" do
    routes = %{
      "https://a.com/1" => {:ok, 302, [{"Location", "https://a.com/2"}]},
      "https://a.com/2" => {:ok, 302, [{"Location", "https://a.com/1"}]}
    }

    r = RedirectResolver.resolve("https://a.com/1", head: head(routes), max_hops: 3)
    assert r.outcome == :too_many_hops
    assert length(r.hops) == 3
  end

  test "a site that refuses HEAD is named, not counted as an error" do
    r =
      RedirectResolver.resolve("https://a.com/x",
        head: head(%{"https://a.com/x" => {:ok, 405, []}})
      )

    assert r.outcome == :head_refused
  end

  test "a transport error keeps its reason" do
    r =
      RedirectResolver.resolve("https://a.com/x",
        head: head(%{"https://a.com/x" => {:error, :nxdomain}})
      )

    assert %{outcome: :error, error: :nxdomain} = r
  end

  test "resolve_all paces one host sequentially and runs hosts side by side" do
    parent = self()

    slow = fn url, _ ->
      send(parent, {:start, URI.parse(url).host, System.monotonic_time(:millisecond)})
      {:ok, 200, []}
    end

    urls = ["https://a.com/1", "https://a.com/2", "https://b.com/1"]
    results = RedirectResolver.resolve_all(urls, head: slow, gap_ms: 50)

    assert length(results) == 3
    starts = for _ <- 1..3, do: assert_receive({:start, _h, _t})
    [a1, a2] = for {:start, "a.com", t} <- starts, do: t
    assert abs(a2 - a1) >= 50
  end
end
