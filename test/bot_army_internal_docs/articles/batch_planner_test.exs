defmodule BotArmyInternalDocs.Articles.BatchPlannerTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyInternalDocs.Articles.{BatchPlanner, UrlNorm}

  defp c(url, at \\ "2026-12-01T00:00:00Z"), do: %{url: url, at: at}

  describe "UrlNorm.normalize/1" do
    test "one spelling: https, lowercase host, no fragment, tracking or trailing slash" do
      assert {:ok, "https://example.com/a/b?id=2"} =
               UrlNorm.normalize("http://EXAMPLE.com:80/a/b/?utm_source=rss&id=2&fbclid=x#top")
    end

    test "keeps www and sorts what query is left" do
      assert {:ok, "https://www.example.com/p?a=1&z=2"} =
               UrlNorm.normalize("https://www.example.com/p?z=2&a=1&ref=hn")
    end

    test "a bare host and a root slash are the same URL" do
      assert UrlNorm.normalize("https://example.com/") == UrlNorm.normalize("https://example.com")
    end

    test "refuses what is not an http(s) URL" do
      assert UrlNorm.normalize("mailto:x@y.z") == :error
      assert UrlNorm.normalize("") == :error
      assert UrlNorm.normalize(nil) == :error
    end
  end

  describe "plan/3" do
    test "repeat rows and seen URLs are dropped without a request" do
      plan =
        BatchPlanner.plan(
          [
            c("https://a.com/1"),
            c("http://a.com/1/?utm_source=x"),
            c("https://a.com/2"),
            c("not a url")
          ],
          MapSet.new(["https://a.com/2"])
        )

      assert plan.raw == 4
      assert plan.invalid == 1
      assert plan.repeat_rows == 1
      assert plan.already_seen == 1
      assert Enum.map(plan.picks, & &1.url) == ["https://a.com/1"]
    end

    test "one host cannot fill a batch: per-host cap, round-robin across hosts, rest carried" do
      big = for i <- 1..20, do: c("https://big.com/#{i}", "2026-12-01T00:00:#{pad(i)}Z")
      small = [c("https://small.com/1", "2026-11-01T00:00:00Z")]

      plan = BatchPlanner.plan(big ++ small, MapSet.new(), per_host: 3, per_batch: 60)

      assert Enum.frequencies_by(plan.picks, &UrlNorm.host(&1.url)) == %{
               "big.com" => 3,
               "small.com" => 1
             }

      assert Enum.map(Enum.filter(plan.picks, &(UrlNorm.host(&1.url) == "big.com")), & &1.url) ==
               ["https://big.com/20", "https://big.com/19", "https://big.com/18"]

      assert length(plan.carry) == 17
    end

    test "the batch cap holds, and picks alternate hosts" do
      urls = for h <- ~w(a b c), i <- 1..5, do: c("https://#{h}.com/#{i}")
      plan = BatchPlanner.plan(urls, MapSet.new(), per_host: 5, per_batch: 4)

      assert length(plan.picks) == 4

      assert plan.picks
             |> Enum.take(3)
             |> Enum.map(&UrlNorm.host(&1.url))
             |> Enum.uniq()
             |> length() == 3
    end

    test "title-only hosts are never picked" do
      plan =
        BatchPlanner.plan([c("https://paywall.com/1"), c("https://open.com/1")], MapSet.new(),
          title_only: ["paywall.com"]
        )

      assert plan.title_only == 1
      assert Enum.map(plan.picks, & &1.url) == ["https://open.com/1"]
    end
  end

  describe "batches_to_drain/2" do
    test "a backlog on one host drains at the per-host cap" do
      assert BatchPlanner.batches_to_drain(%{"bloomberg.com" => 837}, per_host: 5) == 168
    end

    test "many small hosts drain at the batch cap" do
      hosts = for i <- 1..100, into: %{}, do: {"h#{i}.com", 1}
      assert BatchPlanner.batches_to_drain(hosts, per_host: 5, per_batch: 60) == 2
    end

    test "nothing to drain is zero batches" do
      assert BatchPlanner.batches_to_drain(%{}) == 0
      assert BatchPlanner.batches_to_drain(%{"a.com" => 0}) == 0
    end
  end

  defp pad(i), do: String.pad_leading("#{i}", 2, "0")
end
