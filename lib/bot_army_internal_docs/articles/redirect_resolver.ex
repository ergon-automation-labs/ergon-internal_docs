defmodule BotArmyInternalDocs.Articles.RedirectResolver do
  @moduledoc """
  Resolves where an article URL really lives using HEAD requests, one hop at a time.

  Redirects are never auto-followed: each `Location` is read, normalised, recorded as
  a hop, and requested next, up to `:max_hops`. Every spelling along the chain is an
  alias of the same article, so the next time any of them appears it is dropped
  without a request.

  Requests are paced per host: one host's URLs run sequentially with `:gap_ms`
  between them, and at most `:concurrency` hosts run at once. A site that refuses
  HEAD (405/501) is reported as `:head_refused` with the URL as it stood — the fetch
  step can still GET it.
  """

  alias BotArmyInternalDocs.Articles.UrlNorm

  @defaults [max_hops: 5, gap_ms: 10_000, concurrency: 4, timeout_ms: 10_000]
  @user_agent "Mozilla/5.0 (compatible; article-reader/0.1)"

  @type result :: %{
          url: String.t(),
          final: String.t(),
          hops: [String.t()],
          status: integer() | nil,
          outcome: :ok | :redirected | :head_refused | :too_many_hops | :error,
          error: term()
        }

  @spec resolve_all([String.t()], keyword()) :: [result()]
  def resolve_all(urls, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)

    urls
    |> Enum.group_by(&UrlNorm.host/1)
    |> Task.async_stream(fn {_host, host_urls} -> resolve_host(host_urls, opts) end,
      max_concurrency: opts[:concurrency],
      timeout: :infinity,
      ordered: false
    )
    |> Enum.flat_map(fn {:ok, results} -> results end)
  end

  defp resolve_host(urls, opts) do
    urls
    |> Enum.with_index()
    |> Enum.map(fn {url, i} ->
      if i > 0, do: Process.sleep(opts[:gap_ms])
      resolve(url, opts)
    end)
  end

  @spec resolve(String.t(), keyword()) :: result()
  def resolve(url, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    head = Keyword.get(opts, :head, &head/2)
    hop(url, url, [], head, opts)
  end

  defp hop(origin, current, hops, head, opts) do
    if length(hops) >= opts[:max_hops],
      do: result(origin, current, hops, nil, :too_many_hops),
      else: request_hop(origin, current, hops, head, opts)
  end

  defp request_hop(origin, current, hops, head, opts) do
    case head.(current, opts[:timeout_ms]) do
      {:ok, status, headers} when status in 300..399 ->
        case location(headers, current) do
          {:ok, next} when next != current -> hop(origin, next, hops ++ [next], head, opts)
          _ -> result(origin, current, hops, status, outcome(hops))
        end

      {:ok, status, _headers} when status in [405, 501] ->
        result(origin, current, hops, status, :head_refused)

      {:ok, status, _headers} ->
        result(origin, current, hops, status, outcome(hops))

      {:error, reason} ->
        Map.put(result(origin, current, hops, nil, :error), :error, reason)
    end
  end

  defp outcome([]), do: :ok
  defp outcome(_hops), do: :redirected

  defp result(origin, final, hops, status, outcome) do
    %{url: origin, final: final, hops: hops, status: status, outcome: outcome, error: nil}
  end

  defp location(headers, base) do
    headers
    |> Enum.find_value(fn {k, v} -> if String.downcase(to_string(k)) == "location", do: v end)
    |> case do
      nil -> :error
      loc -> base |> URI.merge(loc) |> URI.to_string() |> UrlNorm.normalize()
    end
  end

  defp head(url, timeout) do
    case HTTPoison.head(url, [{"User-Agent", @user_agent}],
           follow_redirect: false,
           recv_timeout: timeout,
           timeout: timeout
         ) do
      {:ok, %HTTPoison.Response{status_code: status, headers: headers}} ->
        {:ok, status, headers}

      {:error, %HTTPoison.Error{reason: reason}} ->
        {:error, reason}
    end
  end
end
