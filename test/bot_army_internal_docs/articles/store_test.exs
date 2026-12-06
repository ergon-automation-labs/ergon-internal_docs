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
end
