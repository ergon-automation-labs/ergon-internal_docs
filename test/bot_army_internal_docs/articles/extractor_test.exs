defmodule BotArmyInternalDocs.Articles.ExtractorTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyInternalDocs.Articles.Extractor

  defp para(n),
    do:
      "Paragraph #{n} of the story says something specific enough to be read as prose, " <>
        "with a clause, a number like #{n * 17}, and a full stop at the end."

  defp article_html(extra_head \\ "", n \\ 6) do
    body = Enum.map_join(1..n, "\n", &"<p>#{para(&1)}</p>")

    """
    <html><head><title>Fallback title</title>#{extra_head}</head>
    <body>
      <nav><a href="/">Home</a><a href="/about">About us and the very long menu entry</a></nav>
      <header><h1>Site banner that is not the story headline</h1></header>
      <article><h2>The story headline that belongs to the article</h2>#{body}</article>
      <aside><p>Related: ten things you must read right now before you leave this page</p></aside>
      <div class="comments"><p>First! A comment long enough to look like a real paragraph here.</p></div>
      <footer><p>Copyright 2026 Example Media, all rights reserved worldwide, see terms.</p></footer>
      <script>var tracking = "this must never appear in the text of any article at all";</script>
    </body></html>
    """
  end

  test "reads the article body and nothing around it" do
    assert {:ok, r} = Extractor.extract(article_html(), "https://example.com/story")

    assert r.text =~ "The story headline that belongs to the article"
    assert r.text =~ "Paragraph 1 of the story"
    assert r.text =~ "Paragraph 6 of the story"
    refute r.text =~ "Site banner"
    refute r.text =~ "Related: ten things"
    refute r.text =~ "First! A comment"
    refute r.text =~ "Copyright 2026"
    refute r.text =~ "tracking"
    assert r.paragraphs == 7
  end

  test "with several <article> elements the one with the most text is the story, not the first" do
    card = fn n -> "<article><p>Related card number #{n} with a headline long enough to count.</p></article>" end

    html = """
    <html><body><main>
      #{card.(1)}#{card.(2)}
      <article><h2>The real story headline for this page</h2>#{para_tags(6)}</article>
      #{card.(3)}
    </main></body></html>
    """

    {:ok, r} = Extractor.extract(html, "https://example.com/x")

    assert r.text =~ "The real story headline"
    assert r.text =~ "Paragraph 6 of the story"
    refute r.text =~ "Related card"
    assert Extractor.classify(r) == :fetched
  end

  test "when no <article> is big enough, a bigger <main> is used instead" do
    html = """
    <html><body>
      <article><p>One small card that is far too short to be the story on this page.</p></article>
      <main>#{para_tags(6)}</main>
    </body></html>
    """

    {:ok, r} = Extractor.extract(html, "https://example.com/x")
    assert Extractor.classify(r) == :fetched
    refute r.text =~ "small card"
  end

  test "a full article is :fetched" do
    {:ok, r} = Extractor.extract(article_html(), "https://example.com/story")
    assert Extractor.classify(r) == :fetched
  end

  test "a paywall teaser is :partial: two paragraphs and a subscribe prompt" do
    html = """
    <html><body><article>
      <p>#{para(1)}</p><p>#{para(2)}</p>
      <div class="paywall"><p>Subscribe to keep reading this story and everything else we publish.</p></div>
    </article></body></html>
    """

    {:ok, r} = Extractor.extract(html, "https://example.com/story")
    assert Extractor.classify(r) == :partial
  end

  test "a cookie wall or login page with no article is :partial" do
    html = "<html><body><div><p>We use cookies.</p><button>Accept</button></div></body></html>"
    {:ok, r} = Extractor.extract(html, "https://example.com/x")
    assert r.text == ""
    assert Extractor.classify(r) == :partial
  end

  test "enough characters in one giant block is still :partial: it needs separate blocks" do
    html = "<html><body><article><p>#{String.duplicate("word ", 400)}</p></article></body></html>"
    {:ok, r} = Extractor.extract(html, "https://example.com/x")
    assert String.length(r.text) > 800
    assert r.paragraphs == 1
    assert Extractor.classify(r) == :partial
  end

  test "with no <article> it falls back to <main>, then to <body>" do
    main = "<html><body><nav><p>#{para(9)}</p></nav><main>#{para_tags(4)}</main></body></html>"
    {:ok, r} = Extractor.extract(main, "https://example.com/x")
    assert r.paragraphs == 4
    refute r.text =~ "Paragraph 9"

    body = "<html><body>#{para_tags(4)}</body></html>"
    {:ok, r} = Extractor.extract(body, "https://example.com/x")
    assert r.paragraphs == 4
  end

  test "repeated neighbouring lines (a pull quote echoed twice) are kept once" do
    html =
      "<html><body><article><p>#{para(1)}</p><blockquote>#{para(1)}</blockquote><p>#{para(2)}</p></article></body></html>"

    {:ok, r} = Extractor.extract(html, "https://example.com/x")
    assert r.paragraphs == 2
  end

  describe "title" do
    test "og:title wins, then <title>, then the first <h1>" do
      og = ~s(<meta property="og:title" content="The real headline">)

      assert {:ok, %{title: "The real headline"}} =
               Extractor.extract(article_html(og), "https://e.com/x")

      assert {:ok, %{title: "Fallback title"}} =
               Extractor.extract(article_html(), "https://e.com/x")

      assert {:ok, %{title: "Only a heading"}} =
               Extractor.extract(
                 "<html><body><h1>Only a heading</h1></body></html>",
                 "https://e.com/x"
               )
    end
  end

  describe "canonical" do
    test "link rel=canonical, resolved against the page URL and normalised" do
      head = ~s(<link rel="canonical" href="/story/42/?utm_source=feed">)

      assert {:ok, %{canonical: "https://example.com/story/42"}} =
               Extractor.extract(article_html(head), "https://example.com/amp/story/42")
    end

    test "falls back to og:url; none at all is nil" do
      head = ~s(<meta property="og:url" content="https://other.example.org/a/">)

      assert {:ok, %{canonical: "https://other.example.org/a"}} =
               Extractor.extract(article_html(head), "https://example.com/x")

      assert {:ok, %{canonical: nil}} = Extractor.extract(article_html(), "https://example.com/x")
    end

    test "a canonical that is not an http(s) URL is ignored" do
      head = ~s|<link rel="canonical" href="javascript:void(0)">|

      assert {:ok, %{canonical: nil}} =
               Extractor.extract(article_html(head), "https://example.com/x")
    end
  end

  test "input that is not a string is refused, not crashed on" do
    assert {:error, :not_html} = Extractor.extract(nil, "https://example.com/x")
  end

  defp para_tags(n), do: Enum.map_join(1..n, "", &"<p>#{para(&1)}</p>")
end
