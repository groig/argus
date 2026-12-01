defmodule Argus.OAuth.TokenPair do
  use Ecto.Schema

  schema "oauth_token_pairs" do
    belongs_to :grant, Argus.OAuth.Grant
    field :scopes, {:array, :string}
    field :access_hash, :binary, redact: true
    field :refresh_hash, :binary, redact: true
    field :access_expires_at, :utc_datetime
    field :refresh_used_at, :utc_datetime
  end
end
