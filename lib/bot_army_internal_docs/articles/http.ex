defmodule BotArmyInternalDocs.Articles.Http do
  @moduledoc """
  The real GET behind `PageFetch`, and the cached robots.txt lookup.

  Redirects are followed (at most 5) and the URL the answer came from is returned, so the
  canonical URL in the page can be resolved against where it was actually served.
  """

  alias BotArmyInternalDocs.Articles.{PageFetch, Robots}

  @timeout_ms 15_000
  @robots_ttl_s 24 * 3600
  @table :article_robots

  @doc "`url -> {:ok, status, headers, body, final_url} | {:error, reason}`"
  @spec get(String.t()) :: {:ok, integer(), list(), binary(), String.t()} | {:error, term()}
  def get(url) do
    case HTTPoison.get(
           url,
           [
             {"User-Agent", PageFetch.user_agent()},
             {"Accept", "text/html,application/xhtml+xml"}
           ],
           follow_redirect: true,
           max_redirect: 5,
           recv_timeout: @timeout_ms,
           timeout: @timeout_ms
         ) do
      {:ok,
       %HTTPoison.Response{status_code: status, headers: headers, body: body, request_url: final}} ->
        {:ok, status, headers, body, final || url}

      {:error, %HTTPoison.Error{reason: reason}} ->
        {:error, reason}
    end
  end

  @doc "Idempotent: creates the robots cache table owned by the calling process if it is missing."
  def ensure_cache do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, read_concurrency: true])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  `host -> {:ok, rules} | :unknown`. A readable robots.txt (or a 4xx, meaning none) is cached
  for 24 hours; an unreadable one is not, so the next round asks again.
  """
  @spec robots(String.t(), (String.t() -> term())) :: {:ok, Robots.rules()} | :unknown
  def robots(host, get \\ &get/1) do
    ensure_cache()
    now = System.system_time(:second)

    case :ets.lookup(@table, host) do
      [{^host, rules, at}] when now - at < @robots_ttl_s ->
        {:ok, rules}

      _ ->
        response =
          case get.("https://#{host}/robots.txt") do
            {:ok, status, _headers, body, _final} -> {:ok, status, body}
            {:error, reason} -> {:error, reason}
          end

        case Robots.policy(response) do
          {:ok, rules} ->
            :ets.insert(@table, {host, rules, now})
            {:ok, rules}

          :unknown ->
            :unknown
        end
    end
  end
end
