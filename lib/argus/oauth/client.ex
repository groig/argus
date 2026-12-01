defmodule Argus.OAuth.Client do
  use Ecto.Schema
  import Ecto.Changeset

  schema "oauth_clients" do
    field :name, :string
    field :client_id, :string
    field :secret_hash, :binary, redact: true
    field :redirect_uris, {:array, :string}

    timestamps(type: :utc_datetime, updated_at: false)
  end

  def changeset(client, attrs) do
    client
    |> cast(attrs, [:name, :redirect_uris])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name, :redirect_uris])
    |> validate_length(:name, max: 80)
    |> validate_length(:redirect_uris, min: 1, max: 10)
    |> validate_change(:redirect_uris, fn :redirect_uris, uris ->
      if Enum.all?(uris, &valid_redirect_uri?/1),
        do: [],
        else: [redirect_uris: "use absolute HTTPS URLs without credentials or fragments"]
    end)
    |> unique_constraint(:client_id)
  end

  defp valid_redirect_uri?(uri) when is_binary(uri) and byte_size(uri) <= 2048 do
    with true <- Regex.match?(~r/\A[\x21-\x5b\x5d-\x7e]+\z/, uri),
         {:ok, %URI{scheme: "https", host: host, userinfo: nil, fragment: nil, query: query}} <-
           URI.new(uri),
         true <- is_binary(host) and host != "" do
      Enum.all?(URI.query_decoder(query || ""), fn {key, _value} ->
        key not in ~w(code state iss error error_description error_uri)
      end)
    else
      _ -> false
    end
  end

  defp valid_redirect_uri?(_uri), do: false
end
