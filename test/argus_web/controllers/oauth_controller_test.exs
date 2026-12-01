defmodule ArgusWeb.OAuthControllerTest do
  use ArgusWeb.ConnCase, async: true

  import Argus.AccountsFixtures
  import Argus.OAuthFixtures

  alias Argus.OAuth
  alias Argus.OAuth.{Grant, TokenPair}
  alias Argus.Repo

  setup :register_and_log_in_user

  setup do
    {client, secret} = oauth_client_fixture()
    %{client: client, secret: secret}
  end

  test "publishes discovery from the configured issuer" do
    conn = get(build_conn(), ~p"/.well-known/oauth-authorization-server")
    issuer = ArgusWeb.Endpoint.url()

    assert %{
             "issuer" => ^issuer,
             "authorization_endpoint" => authorization,
             "token_endpoint" => token,
             "revocation_endpoint" => revoke,
             "scopes_supported" => ["errors:read", "errors:write"],
             "response_types_supported" => ["code"],
             "grant_types_supported" => ["authorization_code", "refresh_token"],
             "code_challenge_methods_supported" => ["S256"],
             "token_endpoint_auth_methods_supported" => [
               "client_secret_basic",
               "client_secret_post"
             ],
             "authorization_response_iss_parameter_supported" => true
           } = json_response(conn, 200)

    assert authorization == issuer <> "/oauth/authorize"
    assert token == issuer <> "/oauth/token"
    assert revoke == issuer <> "/oauth/revoke"
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "sign-in is required and the authorization request survives login", %{client: client} do
    request = ~p"/oauth/authorize?#{authorize_params(client)}"
    conn = get(build_conn(), request)
    assert redirected_to(conn) == ~p"/login"
    assert get_session(conn, :user_return_to) == request
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "shows framed-protected consent and exchanges a code with S256 and Basic auth", context do
    {proof, conn} = consent(context)
    assert get_resp_header(conn, "content-security-policy") |> hd() =~ "frame-ancestors 'none'"
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]

    callback = decision(context, proof, "allow")

    assert %{"code" => code, "state" => "browser + state", "source" => "argus", "iss" => issuer} =
             callback

    assert issuer == ArgusWeb.Endpoint.url()

    conn =
      build_conn()
      |> put_req_header(
        "authorization",
        Plug.BasicAuth.encode_basic_auth(context.client.client_id, context.secret)
      )
      |> form_post(~p"/oauth/token", %{
        "grant_type" => "authorization_code",
        "code" => code,
        "code_verifier" => pkce_verifier()
      })

    assert %{
             "access_token" => access,
             "refresh_token" => refresh,
             "token_type" => "Bearer",
             "scope" => "errors:read errors:write",
             "expires_in" => 3600
           } = json_response(conn, 200)

    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "pragma") == ["no-cache"]
    [grant] = Repo.all(Grant)
    [pair] = Repo.all(TokenPair)
    assert grant.code_hash == :crypto.hash(:sha256, code)
    assert pair.access_hash == :crypto.hash(:sha256, access)
    assert pair.refresh_hash == :crypto.hash(:sha256, refresh)
    assert DateTime.diff(pair.access_expires_at, grant.code_used_at) == 3600
    assert DateTime.diff(grant.expires_at, grant.code_used_at) == 30 * 24 * 3600
  end

  test "cancellation returns state without creating a grant", context do
    {proof, _} = consent(context)

    assert %{"error" => "access_denied", "state" => "browser + state"} =
             decision(context, proof, "deny")

    assert Repo.aggregate(Grant, :count) == 0
  end

  test "consent cannot be submitted for another signed-in user", context do
    {proof, _} = consent(context)

    response =
      build_conn()
      |> log_in_user(user_fixture())
      |> post(~p"/oauth/authorize", %{"decision" => "allow", "consent" => proof})

    assert html_response(response, 400)
    assert Repo.aggregate(Grant, :count) == 0
  end

  test "approval requires a CSRF token", context do
    {proof, _} = consent(context)

    assert_error_sent 403, fn ->
      context.conn
      |> put_private(:plug_skip_csrf_protection, false)
      |> post(~p"/oauth/authorize", %{"decision" => "allow", "consent" => proof})
    end

    assert Repo.aggregate(Grant, :count) == 0
  end

  test "unregistered redirects, duplicate parameters and missing state stay local", %{
    conn: conn,
    client: client
  } do
    params = authorize_params(client)
    wrong_redirect = Map.update!(params, "redirect_uri", &(&1 <> "&unexpected=1"))
    request = ~p"/oauth/authorize?#{params}"

    for path <- [
          ~p"/oauth/authorize?#{wrong_redirect}",
          request <> "&state=other",
          ~p"/oauth/authorize?#{Map.delete(params, "state")}"
        ] do
      response = get(conn, path)
      assert html_response(response, 400)
      assert get_resp_header(response, "location") == []
    end
  end

  test "requires S256 and rejects implicit response types", %{conn: conn, client: client} do
    for {attrs, error} <- [
          {%{"code_challenge_method" => "plain"}, "invalid_request"},
          {%{"code_challenge" => ""}, "invalid_request"},
          {%{"response_type" => "token"}, "unsupported_response_type"},
          {%{"scope" => "admin"}, "invalid_scope"}
        ] do
      response = get(conn, ~p"/oauth/authorize?#{Map.merge(authorize_params(client), attrs)}")
      assert %{"error" => ^error, "state" => "browser + state"} = callback_params(response)
    end
  end

  test "wrong verifier, redirect and client fail without consuming the code", context do
    code = approve(context)
    valid = code_params(context, code)

    for params <- [
          Map.put(valid, "code_verifier", String.duplicate("b", 43)),
          Map.update!(valid, "redirect_uri", &(&1 <> "&unexpected=1"))
        ] do
      assert %{"error" => "invalid_grant"} =
               client_post(context, ~p"/oauth/token", params) |> json_response(400)
    end

    {other, secret} = oauth_client_fixture()

    assert %{"error" => "invalid_grant"} =
             client_post(%{client: other, secret: secret}, ~p"/oauth/token", valid)
             |> json_response(400)

    assert %{"access_token" => _} =
             client_post(context, ~p"/oauth/token", valid) |> json_response(200)
  end

  test "a valid code replay revokes issued tokens", context do
    params = code_params(context, approve(context))

    assert %{"access_token" => access} =
             client_post(context, ~p"/oauth/token", params) |> json_response(200)

    assert %{"error" => "invalid_grant"} =
             client_post(context, ~p"/oauth/token", Map.put(params, "code_verifier", "bad"))
             |> json_response(400)

    assert OAuth.authenticate_access(access)

    assert %{"error" => "invalid_grant"} =
             client_post(context, ~p"/oauth/token", params) |> json_response(400)

    refute OAuth.authenticate_access(access)
  end

  test "an expired authorization code cannot be exchanged", context do
    code = approve(context)
    [grant] = Repo.all(Grant)
    assert DateTime.diff(grant.expires_at, grant.inserted_at) in 299..300
    Repo.update_all(Grant, set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)])

    assert %{"error" => "invalid_grant"} =
             client_post(context, ~p"/oauth/token", code_params(context, code))
             |> json_response(400)
  end

  test "refresh rotates, may narrow the access scope, and replay revokes just that family",
       context do
    first = tokens(context)
    unrelated = tokens(context)
    request = refresh_params(first["refresh_token"])
    response = client_post(context, ~p"/oauth/token", Map.put(request, "scope", "errors:read"))

    assert %{"refresh_token" => rotated, "access_token" => new_access, "scope" => "errors:read"} =
             json_response(response, 200)

    refute rotated == first["refresh_token"]
    refute new_access == first["access_token"]
    assert {_, ["errors:read"], _} = OAuth.authenticate_access(new_access)

    assert %{"error" => "invalid_grant"} =
             client_post(context, ~p"/oauth/token", request) |> json_response(400)

    assert %{"error" => "invalid_grant"} =
             client_post(context, ~p"/oauth/token", refresh_params(rotated)) |> json_response(400)

    refute OAuth.authenticate_access(first["access_token"])
    refute OAuth.authenticate_access(new_access)
    assert OAuth.authenticate_access(unrelated["access_token"])
  end

  test "expired access and refresh credentials are rejected", context do
    issued = tokens(context)
    past = DateTime.add(DateTime.utc_now(:second), -1)
    Repo.update_all(TokenPair, set: [access_expires_at: past])
    refute OAuth.authenticate_access(issued["access_token"])

    Repo.update_all(Grant, set: [expires_at: past])

    assert %{"error" => "invalid_grant"} =
             client_post(context, ~p"/oauth/token", refresh_params(issued["refresh_token"]))
             |> json_response(400)
  end

  test "client revocation is idempotent and only affects that client's tokens", context do
    issued = tokens(context)
    {other, secret} = oauth_client_fixture()
    revoke = %{"token" => issued["refresh_token"], "token_type_hint" => "refresh_token"}

    conn = client_post(%{client: other, secret: secret}, ~p"/oauth/revoke", revoke)
    assert response(conn, 200) == ""
    assert OAuth.authenticate_access(issued["access_token"])

    for _ <- 1..2 do
      conn = client_post(context, ~p"/oauth/revoke", revoke)
      assert response(conn, 200) == ""
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end

    refute OAuth.authenticate_access(issued["access_token"])

    assert %{"error" => "invalid_grant"} =
             client_post(context, ~p"/oauth/token", refresh_params(issued["refresh_token"]))
             |> json_response(400)
  end

  test "machine endpoints reject invalid client credentials and duplicate form parameters",
       context do
    conn =
      client_post(%{context | secret: "incorrect"}, ~p"/oauth/token", %{
        "grant_type" => "refresh_token"
      })

    assert json_response(conn, 401) == %{"error" => "invalid_client"}
    assert get_resp_header(conn, "www-authenticate") == [~s(Basic realm="Argus OAuth")]

    conn =
      form_post(
        build_conn(),
        ~p"/oauth/token",
        "grant_type=refresh_token&%67rant_type=authorization_code"
      )

    assert json_response(conn, 400) == %{"error" => "invalid_request"}
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "token endpoint limits requests per peer" do
    peer = %{build_conn() | remote_ip: {192, 0, 2, 14}}

    for _ <- 1..60 do
      assert json_response(form_post(peer, ~p"/oauth/token", %{}), 401) == %{
               "error" => "invalid_client"
             }
    end

    conn = form_post(peer, "/%6fauth/token", %{})
    assert json_response(conn, 429) == %{"error" => "temporarily_unavailable"}
    assert [seconds] = get_resp_header(conn, "retry-after")
    assert String.to_integer(seconds) in 1..60
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  defp authorize_params(client) do
    %{
      "client_id" => client.client_id,
      "redirect_uri" => hd(client.redirect_uris),
      "scope" => "errors:read errors:write",
      "state" => "browser + state",
      "response_type" => "code",
      "code_challenge_method" => "S256",
      "code_challenge" => pkce_challenge()
    }
  end

  defp consent(%{conn: conn, client: client}) do
    consent_conn = get(conn, ~p"/oauth/authorize?#{authorize_params(client)}")
    doc = consent_conn |> html_response(200) |> LazyHTML.from_document()
    assert [_] = doc |> LazyHTML.query("#oauth-allow") |> LazyHTML.attribute("id")
    assert [_] = doc |> LazyHTML.query("#oauth-deny") |> LazyHTML.attribute("id")

    assert [proof] =
             doc
             |> LazyHTML.query("#oauth-consent-form [name=consent]")
             |> LazyHTML.attribute("value")

    {proof, consent_conn}
  end

  defp decision(%{conn: conn}, proof, decision) do
    response = post(conn, ~p"/oauth/authorize", %{"decision" => decision, "consent" => proof})
    assert get_resp_header(response, "cache-control") == ["no-store"]
    callback_params(response)
  end

  defp callback_params(conn) do
    redirected_to(conn, 303) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
  end

  defp approve(context) do
    {proof, _} = consent(context)
    decision(context, proof, "allow")["code"]
  end

  defp tokens(context) do
    client_post(context, ~p"/oauth/token", code_params(context, approve(context)))
    |> json_response(200)
  end

  defp code_params(context, code) do
    %{
      "grant_type" => "authorization_code",
      "code" => code,
      "code_verifier" => pkce_verifier(),
      "redirect_uri" => hd(context.client.redirect_uris)
    }
  end

  defp refresh_params(token), do: %{"grant_type" => "refresh_token", "refresh_token" => token}

  defp client_post(%{client: client, secret: secret}, path, params) do
    form_post(
      build_conn(),
      path,
      Map.merge(params, %{"client_id" => client.client_id, "client_secret" => secret})
    )
  end

  defp form_post(conn, path, params) when is_map(params),
    do: form_post(conn, path, URI.encode_query(params))

  defp form_post(conn, path, body) do
    conn
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post(path, body)
  end
end
