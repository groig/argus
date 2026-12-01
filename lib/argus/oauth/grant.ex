defmodule Argus.OAuth.Grant do
  use Ecto.Schema

  schema "oauth_grants" do
    belongs_to :client, Argus.OAuth.Client
    belongs_to :user, Argus.Accounts.User
    field :scopes, {:array, :string}
    field :redirect_uri, :string
    field :code_challenge, :string, redact: true
    field :code_hash, :binary, redact: true
    field :code_used_at, :utc_datetime
    field :expires_at, :utc_datetime
    field :revoked_at, :utc_datetime
    field :last_used_at, :utc_datetime

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
