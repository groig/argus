defmodule Argus.OAuthFixtures do
  alias Argus.Accounts.Scope
  alias Argus.OAuth

  import Argus.AccountsFixtures, only: [admin_fixture: 0]

  def oauth_client_fixture(attrs \\ %{}) do
    defaults = %{
      name: "Switchboard",
      redirect_uris: ["https://client.example/callback?source=argus"]
    }

    {:ok, client_and_secret} =
      OAuth.create_client(Scope.for_user(admin_fixture()), Map.merge(defaults, attrs))

    client_and_secret
  end

  def pkce_verifier, do: String.duplicate("a", 43)

  def pkce_challenge do
    :sha256 |> :crypto.hash(pkce_verifier()) |> Base.url_encode64(padding: false)
  end

  def oauth_tokens_fixture(scope, client, scopes) do
    code =
      OAuth.approve(scope, client, %{
        redirect_uri: hd(client.redirect_uris),
        scopes: scopes,
        code_challenge: pkce_challenge()
      })

    {:ok, tokens} = OAuth.exchange_code(client, code, pkce_verifier(), nil)
    tokens
  end
end
