defmodule BotArmyInternalDocs.Articles.UrlNorm do
  @moduledoc """
  One spelling per article URL, without touching the network.

  Lowercases scheme and host, upgrades http to https, drops the fragment, tracking
  parameters (`utm_*`, `ref`, `fbclid`, `gclid`, `mc_*`), a default port and a trailing
  slash, and sorts the remaining query. `www.` is kept: some sites serve different
  content on it, and a redirect hop will say so when it matters.
  """

  @tracking ~r/^(utm_.*|ref|ref_src|fbclid|gclid|mc_cid|mc_eid|igshid|si)$/i

  @spec normalize(String.t() | nil) :: {:ok, String.t()} | :error
  def normalize(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: scheme, host: host} = uri
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok,
         %URI{
           scheme: "https",
           host: String.downcase(host),
           port: nil,
           path: path(uri.path),
           query: query(uri.query)
         }
         |> URI.to_string()}

      _ ->
        :error
    end
  end

  def normalize(_url), do: :error

  @spec host(String.t()) :: String.t()
  def host(url), do: URI.parse(url).host || ""

  defp path(nil), do: nil
  defp path("/"), do: nil
  defp path(p), do: String.trim_trailing(p, "/")

  defp query(nil), do: nil

  defp query(q) do
    q
    |> URI.query_decoder()
    |> Enum.reject(fn {k, _} -> Regex.match?(@tracking, k) end)
    |> Enum.sort()
    |> case do
      [] -> nil
      pairs -> URI.encode_query(pairs)
    end
  end
end
