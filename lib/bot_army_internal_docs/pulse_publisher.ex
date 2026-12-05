defmodule BotArmyInternalDocs.PulsePublisher do
  @moduledoc "Emits periodic heartbeat and version telemetry for the internal docs bot."
  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.NATS.Publisher
  alias BotArmyLibraryRuntime.SynapseHealth

  alias BotArmyInternalDocs.Stores.DocSourceStore

  @version Mix.Project.config()[:version]
  @publish_interval_ms 30 * 1000
  @initial_delay_ms 5_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Process.send_after(self(), :publish_pulse, @initial_delay_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:publish_pulse, state) do
    publish_pulse()
    Process.send_after(self(), :publish_pulse, @publish_interval_ms)
    {:noreply, state}
  end

  def publish_pulse do
    health = health_signal()

    payload = %{
      "bot_id" => "internal_docs",
      "status" => "alive",
      "health" => health,
      "version" => @version,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    case Publisher.publish("bot.internal_docs.pulse", payload) do
      {:ok, _} ->
        SynapseHealth.publish(
          source: "bot_army_internal_docs",
          service: "internal_docs",
          health_signal: health
        )

        Logger.debug("[PulsePublisher] Pulse sent")
        :ok

      {:error, reason} ->
        Logger.warning("[PulsePublisher] Failed to send pulse: #{inspect(reason)}")
        :error
    end
  end

  defp health_signal do
    case DocSourceStore.list() do
      {:ok, sources} ->
        if Enum.any?(sources, fn s -> s.enabled && (s.error_count || 0) > 0 end),
          do: "degraded",
          else: "nominal"

      _ ->
        "nominal"
    end
  end
end
