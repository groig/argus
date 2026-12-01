defmodule Argus.Repo.Migrations.CreateOauthProvider do
  use Ecto.Migration

  def change do
    create table(:oauth_clients) do
      add :name, :string, null: false
      add :client_id, :string, null: false
      add :secret_hash, :binary, null: false
      add :redirect_uris, {:array, :text}, null: false

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:oauth_clients, [:client_id])

    create table(:oauth_grants) do
      add :client_id, references(:oauth_clients, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :scopes, {:array, :string}, null: false
      add :redirect_uri, :text, null: false
      add :code_challenge, :string, null: false
      add :code_hash, :binary, null: false
      add :code_used_at, :utc_datetime
      add :expires_at, :utc_datetime, null: false
      add :revoked_at, :utc_datetime
      add :last_used_at, :utc_datetime

      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:oauth_grants, [:code_hash])
    create index(:oauth_grants, [:user_id, :client_id])
    create index(:oauth_grants, [:client_id])
    create index(:oauth_grants, [:expires_at])
    create index(:oauth_grants, [:revoked_at], where: "revoked_at IS NOT NULL")

    create table(:oauth_token_pairs) do
      add :grant_id, references(:oauth_grants, on_delete: :delete_all), null: false
      add :scopes, {:array, :string}, null: false
      add :access_hash, :binary, null: false
      add :refresh_hash, :binary, null: false
      add :access_expires_at, :utc_datetime, null: false
      add :refresh_used_at, :utc_datetime
    end

    create index(:oauth_token_pairs, [:grant_id])
    create unique_index(:oauth_token_pairs, [:access_hash])
    create unique_index(:oauth_token_pairs, [:refresh_hash])
  end
end
