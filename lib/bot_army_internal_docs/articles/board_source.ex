defmodule BotArmyInternalDocs.Articles.BoardSource do
  @moduledoc """
  Article candidates from the blackboard's RSS streams. A stream that cannot be
  read is skipped and named, never treated as empty.
  """

  require Logger

  @subject "bridge.nexus.intelligence.blackboard.theory.get"
  @timeout_ms 30_000

  @spec fetch([String.t()], keyword()) :: {[map()], [{String.t(), term()}]}
  def fetch(streams, opts \\ []) do
    request = Keyword.get(opts, :request, &request/1)

    Enum.reduce(streams, {[], []}, fn stream, {cands, failed} ->
      case request.(stream) do
        {:ok, reply} -> {cands ++ candidates(reply), failed}
        {:error, reason} -> {cands, failed ++ [{stream, reason}]}
      end
    end)
  end

  @doc "Candidates from one decoded `theory.get` reply (or a bare theory map)."
  @spec candidates(map()) :: [map()]
  def candidates(reply) do
    theory = get_in(reply, ["data", "theory"]) || reply["data"] || reply

    for e <- theory["evidence"] || [],
        is_map(e),
        url = e["source_url"] || get_in(e, ["metadata", "url"]),
        is_binary(url) do
      %{
        url: url,
        at: e["observed_at"] || e["created_at"],
        stream: theory["id"],
        title: get_in(e, ["metadata", "title"]),
        description: get_in(e, ["metadata", "description"])
      }
    end
  end

  defp request(stream) do
    case BotArmyLibraryRuntime.NATS.Publisher.request(@subject, %{"id" => stream},
           timeout_ms: @timeout_ms
         ) do
      {:ok, %{"ok" => true} = reply} -> {:ok, reply}
      {:ok, other} -> {:error, {:unexpected_reply, Map.take(other, ["ok", "code", "error"])}}
      {:error, reason} -> {:error, reason}
    end
  end
end
