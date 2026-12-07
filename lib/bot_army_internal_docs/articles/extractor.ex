defmodule BotArmyInternalDocs.Articles.Extractor do
  @moduledoc """
  The reading text of an HTML page, its title and the URL it says it lives at.

  Pure: HTML in, a map out. The page's own structure is the only signal used, in this
  order: the first `<article>`, else `<main>`, else `[role=main]`, else `<body>`. Inside
  it, paragraphs, headings, list items, quotes and code are kept; scripts, styles,
  navigation, headers, footers, asides, forms and comment sections are dropped first.

  `classify/1` is the one place that says whether what came back is an article or a stub.
  """

  alias BotArmyInternalDocs.Articles.UrlNorm

  @drop ~w(script style noscript nav header footer aside form iframe svg template button select)
  @drop_selectors ~s(.comments, #comments, .comment-list, .share, .social, [aria-hidden=true])
  @containers ["article", "main", "[role=main]", "body"]
  @text_nodes ~w(p h1 h2 h3 h4 li blockquote pre figcaption)
  @min_line_chars 25
  @min_article_chars 800
  @min_article_paragraphs 3

  @type result :: %{
          title: String.t() | nil,
          canonical: String.t() | nil,
          text: String.t(),
          paragraphs: non_neg_integer()
        }

  @spec extract(String.t(), String.t()) :: {:ok, result()} | {:error, term()}
  def extract(html, url) when is_binary(html) and is_binary(url) do
    case Floki.parse_document(html) do
      {:ok, doc} ->
        lines = lines_of_page(doc)

        {:ok,
         %{
           title: title(doc),
           canonical: canonical(doc, url),
           text: Enum.join(lines, "\n\n"),
           paragraphs: length(lines)
         }}

      {:error, reason} ->
        {:error, {:unparseable, reason}}
    end
  end

  def extract(_html, _url), do: {:error, :not_html}

  @doc """
  `:fetched` when the text reads like an article: at least #{@min_article_chars} characters in
  at least #{@min_article_paragraphs} separate blocks. Anything shorter is `:partial` — a
  paywall teaser, a cookie wall, a login page or a stub — and is not chunked.
  """
  @spec classify(result()) :: :fetched | :partial
  def classify(%{text: text, paragraphs: paragraphs}) do
    if String.length(text) >= @min_article_chars and paragraphs >= @min_article_paragraphs,
      do: :fetched,
      else: :partial
  end

  # Each selector in order is a tier. A page can hold many <article> elements (related-post
  # cards, a story, a comment thread), so within a tier the element with the most text wins,
  # not the first. The first tier whose best element reads like an article is used; if none
  # does, the best of all of them, so the partial report still says what the page held.
  defp lines_of_page(doc) do
    cleaned = doc |> Floki.filter_out(Enum.join(@drop, ",")) |> Floki.filter_out(@drop_selectors)

    tiers =
      Enum.map(@containers, fn selector ->
        cleaned
        |> Floki.find(selector)
        |> Enum.map(&lines/1)
        |> Enum.max_by(&chars/1, fn -> [] end)
      end)

    Enum.find(tiers, &article_like?/1) || Enum.max_by(tiers, &chars/1, fn -> [] end)
  end

  defp chars(lines), do: lines |> Enum.map(&String.length/1) |> Enum.sum()

  defp article_like?(lines),
    do: chars(lines) >= @min_article_chars and length(lines) >= @min_article_paragraphs

  defp lines(container) do
    container
    |> Floki.find(Enum.join(@text_nodes, ","))
    |> Enum.map(&(&1 |> Floki.text(sep: " ") |> squish()))
    |> Enum.filter(&keep?/1)
    |> dedupe_neighbours()
  end

  defp keep?(line), do: String.length(line) >= @min_line_chars

  defp dedupe_neighbours(lines) do
    lines
    |> Enum.chunk_by(& &1)
    |> Enum.map(&hd/1)
  end

  defp squish(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()

  defp title(doc) do
    meta(doc, ~s(meta[property="og:title"])) || first_text(doc, "title") || first_text(doc, "h1")
  end

  defp canonical(doc, url) do
    href =
      doc
      |> Floki.attribute(~s(link[rel="canonical"]), "href")
      |> List.first()
      |> blank() || meta(doc, ~s(meta[property="og:url"]))

    with href when is_binary(href) <- href,
         resolved = url |> URI.merge(href) |> URI.to_string(),
         {:ok, normalized} <- UrlNorm.normalize(resolved) do
      normalized
    else
      _ -> nil
    end
  end

  defp meta(doc, selector),
    do: doc |> Floki.attribute(selector, "content") |> List.first() |> blank()

  defp first_text(doc, selector) do
    case Floki.find(doc, selector) do
      [node | _] -> node |> Floki.text() |> squish() |> blank()
      [] -> nil
    end
  end

  defp blank(nil), do: nil

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
