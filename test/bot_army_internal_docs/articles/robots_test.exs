defmodule BotArmyInternalDocs.Articles.RobotsTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyInternalDocs.Articles.Robots

  defp allowed?(body, path), do: body |> Robots.parse() |> Robots.allowed?(path)

  test "no rules, or an empty Disallow, allows everything" do
    assert allowed?("", "/anything")
    assert allowed?("User-agent: *\nDisallow:\n", "/anything")
  end

  test "Disallow blocks a path prefix, and only that" do
    robots = "User-agent: *\nDisallow: /private/\n"
    refute allowed?(robots, "/private/page")
    assert allowed?(robots, "/public/page")
    assert allowed?(robots, "/privateer")
  end

  test "the longest matching rule wins, and Allow wins a tie" do
    robots = "User-agent: *\nDisallow: /docs/\nAllow: /docs/public/\n"
    assert allowed?(robots, "/docs/public/a")
    refute allowed?(robots, "/docs/secret/a")

    tie = "User-agent: *\nDisallow: /x\nAllow: /x\n"
    assert allowed?(tie, "/x")
  end

  test "* matches any run and a trailing $ anchors the end" do
    robots = "User-agent: *\nDisallow: /*.pdf$\nDisallow: /a*/tmp\n"
    refute allowed?(robots, "/files/report.pdf")
    assert allowed?(robots, "/files/report.pdf?download=1")
    refute allowed?(robots, "/abc/tmp")
    assert allowed?(robots, "/xyz/tmp")
  end

  test "a group naming us beats the * group" do
    robots = """
    User-agent: *
    Disallow: /

    User-agent: article-reader
    Disallow: /private/
    """

    assert allowed?(robots, "/story")
    refute allowed?(robots, "/private/x")
  end

  test "several User-agent lines share one group; unrelated agents are ignored" do
    robots = """
    User-agent: googlebot
    User-agent: *
    Disallow: /nope

    User-agent: badbot
    Disallow: /
    """

    refute allowed?(robots, "/nope/x")
    assert allowed?(robots, "/fine")
  end

  test "comments, blank lines, CRLF and shouting keys are read" do
    robots = "# hi\r\nUSER-AGENT: *   # everyone\r\n\r\nDISALLOW: /a # nope\r\n"
    refute allowed?(robots, "/a/b")
  end

  test "Crawl-delay is returned for the group we are in" do
    assert %{crawl_delay: 7.0} = Robots.parse("User-agent: *\nCrawl-delay: 7\n")
    assert %{crawl_delay: nil} = Robots.parse("User-agent: *\nDisallow: /x\n")
    assert %{crawl_delay: nil} = Robots.parse("User-agent: *\nCrawl-delay: soon\n")
  end

  describe "policy/2" do
    test "2xx parses the file" do
      assert {:ok, rules} = Robots.policy({:ok, 200, "User-agent: *\nDisallow: /x\n"})
      refute Robots.allowed?(rules, "/x")
    end

    test "4xx means there is no robots.txt: allow all" do
      for status <- [401, 403, 404, 410] do
        assert {:ok, rules} = Robots.policy({:ok, status, ""})
        assert Robots.allowed?(rules, "/anything")
      end
    end

    test "5xx, timeouts and transport errors are unknown: request nothing this round" do
      assert Robots.policy({:ok, 503, ""}) == :unknown
      assert Robots.policy({:error, :timeout}) == :unknown
      assert Robots.policy({:error, :nxdomain}) == :unknown
    end
  end
end
