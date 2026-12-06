defmodule BotArmyInternalDocs.Repo.Migrations.CreateArticles do
  use Ecto.Migration

  def change do
    create table(:articles, primary_key: false) do
      add(:id, :string, primary_key: true)
      add(:url, :text, null: false)
      add(:host, :string, null: false)
      add(:stream, :string)
      add(:title, :text)
      add(:description, :text)
      add(:status, :string, null: false, default: "queued")
      add(:duplicate_of, :string)
      add(:content_hash, :string)
      add(:fetch_attempts, :integer, null: false, default: 0)
      add(:last_error, :text)
      add(:first_seen_at, :utc_datetime_usec, null: false)
      add(:fetched_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:articles, [:status]))
    create(index(:articles, [:host]))
    create(index(:articles, [:content_hash]))

    create table(:article_aliases, primary_key: false) do
      add(:url, :text, primary_key: true)
      add(:article_id, references(:articles, type: :string, on_delete: :delete_all), null: false)
      add(:kind, :string, null: false)
      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    create(index(:article_aliases, [:article_id]))

    create table(:article_hosts, primary_key: false) do
      add(:host, :string, primary_key: true)
      add(:title_only, :boolean, null: false, default: false)
      add(:title_only_reason, :text)
      add(:partial_streak, :integer, null: false, default: 0)
      add(:last_request_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end
  end
end
