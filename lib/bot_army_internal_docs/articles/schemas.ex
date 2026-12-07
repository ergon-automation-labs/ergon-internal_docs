defmodule BotArmyInternalDocs.Articles.Article do
  @moduledoc "One article, keyed by `rss-<sha256 of its normalised final URL>`."
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  @statuses ~w(queued fetched partial failed title_only)

  @type t :: %__MODULE__{}

  schema "articles" do
    field(:url, :string)
    field(:host, :string)
    field(:stream, :string)
    field(:title, :string)
    field(:description, :string)
    field(:status, :string, default: "queued")
    field(:duplicate_of, :string)
    field(:content_hash, :string)
    field(:fetch_attempts, :integer, default: 0)
    field(:last_error, :string)
    field(:first_seen_at, :utc_datetime_usec)
    field(:fetched_at, :utc_datetime_usec)
    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses
end

defmodule BotArmyInternalDocs.Articles.Alias do
  @moduledoc """
  Every spelling an article has been seen under. `kind`: `feed` (the feed's URL,
  normalised), `hop` (a redirect step), `final` (where the redirects ended),
  `canonical` (what the page itself declared).
  """
  use Ecto.Schema

  @primary_key {:url, :string, autogenerate: false}

  schema "article_aliases" do
    field(:article_id, :string)
    field(:kind, :string)
    field(:inserted_at, :utc_datetime_usec)
  end
end

defmodule BotArmyInternalDocs.Articles.Host do
  @moduledoc "Per-site state: whether we fetch it at all, and when we last asked it anything."
  use Ecto.Schema

  @primary_key {:host, :string, autogenerate: false}

  schema "article_hosts" do
    field(:title_only, :boolean, default: false)
    field(:title_only_reason, :string)
    field(:partial_streak, :integer, default: 0)
    field(:last_request_at, :utc_datetime_usec)
    timestamps(type: :utc_datetime_usec)
  end
end
