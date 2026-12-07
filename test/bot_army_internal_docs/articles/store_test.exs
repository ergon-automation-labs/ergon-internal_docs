defmodule BotArmyInternalDocs.Articles.StoreTest do
  use ExUnit.Case, async: false
  @moduletag :integration

  alias BotArmyInternalDocs.Articles.{Store, UrlNorm}
  alias BotArmyInternalDocs.Repo
  alias Ecto.Adapters.SQL.Sandbox

  setup_all do
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    case Repo.start_link() do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    :ok
  end

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  defp pick(url), do: %{url: url, at: nil, stream: "rss_ai_stream", title: "T", description: "D"}
  defp now, do: ~U[2026-12-06 16:00:00.000000Z]

  test "a new article is keyed by its final URL and every spelling becomes an alias" do
    res = %{final: "https://a.com/story", hops: ["https://a.com/s", "https://a.com/story"]}

    assert {:new, id} = Store.record(pick("https://t.co/x"), res, now: now())
    assert id == UrlNorm.article_id("https://a.com/story")

    assert Store.known_urls([
             "https://t.co/x",
             "https://a.com/s",
             "https://a.com/story",
             "https://z.com"
           ]) ==
             MapSet.new(["https://t.co/x", "https://a.com/s", "https://a.com/story"])

    assert Store.counts() == %{"queued" => 1}
  end

  test "a second short link to the same story is an alias of the first article" do
    {:new, id} = Store.record(pick("https://a.com/story"), nil, now: now())
    res = %{final: "https://a.com/story", hops: ["https://a.com/story"]}

    assert {:alias_of, ^id} = Store.record(pick("https://bit.ly/y"), res, now: now())
    assert MapSet.member?(Store.known_urls(["https://bit.ly/y"]), "https://bit.ly/y")
    assert Store.counts() == %{"queued" => 1}
  end

  test "an unresolved pick is recorded under its own URL" do
    assert {:new, id} = Store.record(pick("https://b.com/1"), nil, now: now())
    assert id == UrlNorm.article_id("https://b.com/1")
  end

  test "title-only marking keeps the first reason, and touch does not clear it" do
    :ok = Store.mark_title_only(["www.bloomberg.com"], "paywall")
    :ok = Store.mark_title_only(["www.bloomberg.com"], "other reason")
    :ok = Store.touch_hosts(["www.bloomberg.com", "a.com"], now())

    assert Store.title_only_hosts() == ["www.bloomberg.com"]

    assert Repo.get!(BotArmyInternalDocs.Articles.Host, "www.bloomberg.com").title_only_reason ==
             "paywall"
  end

  test "known_urls of nothing is nothing" do
    assert Store.known_urls([]) == MapSet.new()
  end

  describe "fetch queue" do
    alias BotArmyInternalDocs.Articles.{Alias, Article, Host}

    defp insert(id, host, opts \\ []) do
      Repo.insert!(%Article{
        id: id,
        url: "https://#{host}/#{id}",
        host: host,
        title: id,
        status: Keyword.get(opts, :status, "queued"),
        fetch_attempts: Keyword.get(opts, :attempts, 0),
        content_hash: Keyword.get(opts, :hash),
        first_seen_at: Keyword.get(opts, :at, now())
      })
    end

    test "next_queued: newest first, per-host cap, round-robin across hosts" do
      for n <- 1..4, do: insert("a#{n}", "a.com", at: DateTime.add(now(), n, :second))
      insert("b1", "b.com", at: DateTime.add(now(), 1, :second))

      ids = Store.next_queued(10, 2, 0, now()) |> Enum.map(& &1.id)

      assert Enum.sort(ids) == ["a3", "a4", "b1"]
      assert hd(ids) in ["a4", "b1"]
      assert Store.next_queued(2, 2, 0, now()) |> length() == 2
    end

    test "next_queued skips title-only hosts, recently touched hosts, other statuses and spent attempts" do
      insert("t1", "wall.com")
      insert("r1", "recent.com")
      insert("ok1", "fine.com")
      insert("done", "fine.com", status: "fetched")
      insert("spent", "fine.com", attempts: 3)

      :ok = Store.mark_title_only(["wall.com"], "paywall")
      :ok = Store.touch_hosts(["recent.com"], DateTime.add(now(), -2, :second))

      ids = Store.next_queued(10, 5, 10_000, now()) |> Enum.map(& &1.id)
      assert ids == ["ok1"]

      assert "r1" in (Store.next_queued(10, 5, 1_000, now()) |> Enum.map(& &1.id))
    end

    test "mark updates fields and reports a missing article" do
      insert("m1", "m.com")
      assert :ok = Store.mark("m1", %{status: "fetched", title: "Real title", content_hash: "h"})
      assert %{status: "fetched", title: "Real title", content_hash: "h"} = Repo.get!(Article, "m1")
      assert {:error, :not_found} = Store.mark("nope", %{status: "fetched"})
    end

    test "record_failure counts attempts and gives up at the third" do
      insert("f1", "f.com")
      assert :queued = Store.record_failure("f1", :timeout)
      assert :queued = Store.record_failure("f1", {:http, 500})
      assert :failed = Store.record_failure("f1", :timeout)

      assert %{status: "failed", fetch_attempts: 3, last_error: ":timeout"} = Repo.get!(Article, "f1")
      assert Store.next_queued(10, 5, 0, now()) == []
    end

    test "five teasers in a row make a host title-only; a full article resets the streak" do
      for _ <- 1..4, do: assert(:ok = Store.record_host_result("wall.com", :partial))
      assert :ok = Store.record_host_result("wall.com", :fetched)
      assert Repo.get!(Host, "wall.com").partial_streak == 0

      for _ <- 1..4, do: assert(:ok = Store.record_host_result("wall.com", :partial))
      refute "wall.com" in Store.title_only_hosts()

      assert {:title_only, 5} = Store.record_host_result("wall.com", :partial)
      assert "wall.com" in Store.title_only_hosts()
      assert Repo.get!(Host, "wall.com").title_only_reason =~ "5 pages in a row"
    end

    test "alias_owner, alias_article and find_duplicate" do
      insert("o1", "o.com", hash: "same")
      insert("o2", "o.com", hash: "same")
      insert("o3", "o.com", hash: "other")

      :ok = Store.alias_article("o1", [{"https://o.com/canonical", "canonical"}])
      assert Store.alias_owner("https://o.com/canonical") == "o1"
      assert Store.alias_owner("https://o.com/unknown") == nil

      :ok = Store.alias_article("o3", [{"https://o.com/canonical", "canonical"}])
      assert Store.alias_owner("https://o.com/canonical") == "o1"

      assert Store.find_duplicate("same", "o2") == "o1"
      assert Store.find_duplicate("same", "o1") == "o2"
      assert Store.find_duplicate("other", "o3") == nil
      assert Repo.aggregate(Alias, :count) == 1
    end

    test "find_duplicate ignores articles that are themselves duplicates" do
      insert("d1", "d.com", hash: "h")
      Repo.insert!(%Article{id: "d2", url: "https://d.com/d2", host: "d.com", status: "fetched", content_hash: "h", duplicate_of: "d1", first_seen_at: now()})
      assert Store.find_duplicate("h", "d3") == "d1"
    end
  end
end
