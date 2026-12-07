defmodule BotArmyInternalDocs.Articles.PageFetch do
  @moduledoc """
  One article URL to one outcome, without touching the database.

  Order: a video host is skipped without a request; robots.txt must allow the path; then
  one GET (redirects followed, limited), a content-type and size check, and extraction.

  Outcomes:

    * `{:fetched, page}` — an article's text, title, canonical URL and content hash
    * `{:partial, reason, page | nil}` — a teaser, a wall or a non-article answer; no text kept
    * `{:title_only, reason}` — robots.txt forbids it; only the feed's title and description stay
    * `{:failed, reason}` — gone (404/410), final
    * `{:error, reason}` — a failed attempt that counts toward giving up
    * `{:retry_later, reason}` — rate limited, or robots.txt could not be read; not counted

  `deps` supplies `:get` (`url -> {:ok, status, headers, body, final_url} | {:error, reason}`)
  and `:robots` (`host -> {:ok, rules} | :unknown`), so a test never touches the network.
  """

  alias BotArmyInternalDocs.Articles.{Extractor, Robots, UrlNorm}

  @max_body_bytes 3_000_000
  @video_hosts ~w(youtube.com www.youtube.com m.youtube.com youtu.be vimeo.com www.vimeo.com)
  @user_agent "Mozilla/5.0 (compatible; article-reader/0.1)"
  @hash_chars 20_000

  def user_agent, do: @user_agent

  @type outcome ::
          {:fetched, map()}
          | {:partial, String.t(), map() | nil}
          | {:title_only, String.t()}
          | {:failed, term()}
          | {:error, term()}
          | {:retry_later, term()}

  @spec fetch(String.t(), map()) :: outcome()
  def fetch(url, deps) do
    uri = URI.parse(url)

    if uri.host in @video_hosts do
      {:partial, "video page: a transcript is media_ingestion's job", nil}
    else
      case deps.robots.(uri.host) do
        :unknown ->
          {:retry_later, :robots_unreadable}

        {:ok, rules} ->
          if Robots.allowed?(rules, path_and_query(uri)),
            do: get(url, deps),
            else: {:title_only, "robots.txt disallows #{path_and_query(uri)}"}
      end
    end
  end

  @doc "The hash two copies of one story share: the text, lowercased, whitespace squashed, bounded."
  @spec content_hash(String.t()) :: String.t()
  def content_hash(text) do
    text
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.slice(0, @hash_chars)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp get(url, deps) do
    case deps.get.(url) do
      {:ok, status, headers, body, final_url} -> answer(status, headers, body, final_url)
      {:error, reason} -> {:error, reason}
    end
  end

  defp answer(status, _headers, _body, _final) when status in [429, 503],
    do: {:retry_later, {:http, status}}

  defp answer(status, _headers, _body, _final) when status in [404, 410],
    do: {:failed, {:http, status}}

  defp answer(status, _headers, _body, _final) when status in [401, 402, 403],
    do: {:partial, "http #{status}: a login or bot wall", nil}

  defp answer(status, headers, body, final_url) when status in 200..299 do
    cond do
      not html?(headers) ->
        {:partial, "not html: #{content_type(headers) || "no content-type"}", nil}

      byte_size(body) > @max_body_bytes ->
        {:partial, "page is #{byte_size(body)} bytes, over the #{@max_body_bytes} limit", nil}

      true ->
        extract(body, final_url)
    end
  end

  defp answer(status, _headers, _body, _final), do: {:error, {:http, status}}

  defp extract(body, final_url) do
    case Extractor.extract(body, final_url) do
      {:ok, extracted} ->
        verdict = Extractor.classify(extracted)

        page =
          Map.merge(extracted, %{
            content_hash: content_hash(extracted.text),
            final_url: normalized(final_url)
          })

        case verdict do
          :fetched ->
            {:fetched, page}

          :partial ->
            {:partial,
             "#{String.length(page.text)} chars in #{page.paragraphs} blocks, not an article", page}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalized(url) do
    case UrlNorm.normalize(url) do
      {:ok, n} -> n
      :error -> url
    end
  end

  defp path_and_query(%URI{path: path, query: query}) do
    (path || "/") <> if(query, do: "?" <> query, else: "")
  end

  defp html?(headers) do
    case content_type(headers) do
      nil -> true
      type -> String.contains?(type, "html")
    end
  end

  defp content_type(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == "content-type", do: String.downcase(to_string(v))
    end)
  end
end
