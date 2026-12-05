defmodule BotArmyInternalDocs.Repo.Migrations.AddLastErrorToDocSources do
  use Ecto.Migration

  def change do
    alter table(:doc_sources) do
      add(:last_error, :text)
      add(:last_error_at, :utc_datetime_usec)
    end
  end
end
