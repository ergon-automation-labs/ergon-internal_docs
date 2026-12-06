defmodule BotArmyInternalDocs.Release do
  @moduledoc false

  alias BotArmyLibraryRuntime.Ecto.MigrationRunner

  @app :bot_army_internal_docs

  # MigrationRunner.run/1 reports a failed migration by returning {:error, reason}, and
  # `eval` exits 0 on any return value. Salt's migrate step therefore saw success while
  # doc_sources.last_error was never applied (2026-12-06). Raise, so the exit code is real.
  def migrate do
    [repo_module: BotArmyInternalDocs.Repo, app_module: @app]
    |> MigrationRunner.run()
    |> raise_on_error()
  end

  @doc false
  def raise_on_error(:ok), do: :ok

  def raise_on_error({:error, reason}),
    do: raise("internal_docs migrations failed: #{inspect(reason)}")

  def rollback(repo, version) do
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  def create do
    for repo <- repos() do
      case repo.__adapter__().storage_up(repo.config()) do
        :ok -> :ok
        {:error, :already_up} -> :ok
        {:error, term} -> {:error, term}
      end
    end
  end

  def migrate_graph do
    BotArmyInternalDocs.GraphMigrator.run()
  end

  defp repos, do: Application.fetch_env!(@app, :ecto_repos)
end
