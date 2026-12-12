defmodule BotArmyInternalDocs.Application do
  @moduledoc "OTP Application for the Internal Docs bot. Manages doc ingestion, chunking, and NATS consumer."
  use Application

  @env Mix.env()

  @impl true
  def start(_type, _args) do
    children =
      []
      |> maybe_add_repo()
      |> maybe_add_stores()
      |> maybe_add_pulse()
      |> maybe_add_ingestion()
      |> maybe_add_article_batcher()
      |> maybe_add_article_fetcher()
      |> maybe_add_consumer()
      |> Enum.reverse()

    opts = [strategy: :one_for_one, name: BotArmyInternalDocs.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp maybe_add_repo(children) do
    if @env == :test do
      children
    else
      [
        BotArmyInternalDocs.Repo,
        {BotArmyInternalDocs.GraphRepo, restart: :temporary}
        | children
      ]
    end
  end

  defp maybe_add_stores(children) do
    if @env == :test do
      children
    else
      [
        {BotArmyInternalDocs.Stores.DocSourceStore, []},
        {BotArmyInternalDocs.Stores.DocChunkStore, []}
        | children
      ]
    end
  end

  defp maybe_add_pulse(children) do
    if @env == :test, do: children, else: [{BotArmyInternalDocs.PulsePublisher, []} | children]
  end

  defp maybe_add_ingestion(children) do
    if @env == :test do
      children
    else
      [
        BotArmyInternalDocs.Ingestion.Poller,
        BotArmyInternalDocs.Ingestion.EmbedWorker,
        BotArmyInternalDocs.Ingestion.FileWatcher
        | children
      ]
    end
  end

  # Off unless ARTICLE_BATCHER=1: deploying the code must not start asking third-party sites anything.
  defp maybe_add_article_batcher(children) do
    if BotArmyInternalDocs.Articles.Batcher.enabled?(System.get_env("ARTICLE_BATCHER")),
      do: [BotArmyInternalDocs.Articles.Batcher | children],
      else: children
  end

  # Off unless ARTICLE_FETCHER=1: it makes real GET requests to third-party sites.
  defp maybe_add_article_fetcher(children) do
    if BotArmyInternalDocs.Articles.Fetcher.enabled?(System.get_env("ARTICLE_FETCHER", "")),
      do: [BotArmyInternalDocs.Articles.Fetcher | children],
      else: children
  end

  defp maybe_add_consumer(children) do
    if @env == :test, do: children, else: [{BotArmyInternalDocs.NATS.Consumer, []} | children]
  end
end
