defmodule ArgusWeb.OAuthController do
  use ArgusWeb, :controller

  alias Argus.OAuth
  alias ArgusWeb.{Endpoint, Plugs.OAuthRequest}

  @auth_fields ~w(client_id redirect_uri response_type scope state code_challenge code_challenge_method)
  @client_auth_methods ~w(client_secret_basic client_secret_post)
  @consent_salt "oauth consent"
  @consent_max_age 10 * 60

  def metadata(conn, _params) do
    json(conn, %{
      issuer: Endpoint.url(),
      authorization_endpoint: url(~p"/oauth/authorize"),
      token_endpoint: url(~p"/oauth/token"),
      revocation_endpoint: url(~p"/oauth/revoke"),
      scopes_supported: OAuth.scopes(),
      response_types_supported: ["code"],
      response_modes_supported: ["query"],
      grant_types_supported: ~w(authorization_code refresh_token),
      token_endpoint_auth_methods_supported: @client_auth_methods,
      revocation_endpoint_auth_methods_supported: @client_auth_methods,
      code_challenge_methods_supported: ["S256"],
      authorization_response_iss_parameter_supported: true
    })
  end

  def authorize(conn, _params) do
    with {:ok, params} <- OAuthRequest.decode_form(conn.query_string, @auth_fields),
         {:ok, client, request} <- authorization_target(params) do
      case authorization_scopes(params) do
        {:ok, scopes} ->
          request = Map.put(request, :scopes, scopes)
          proof = Phoenix.Token.sign(Endpoint, @consent_salt, {user_id(conn), request})

          render(conn, :consent,
            client: client,
            scopes: scopes,
            form: Phoenix.Component.to_form(%{"consent" => proof})
          )

        {:error, error} ->
          back_to_client(conn, request, error: error)
      end
    else
      _ -> invalid_authorization(conn)
    end
  end

  def decide(conn, _params) do
    user_id = user_id(conn)

    with %{"consent" => proof, "decision" => decision} when is_binary(proof) <- conn.body_params,
         true <- decision in ~w(allow deny),
         {:ok, {^user_id, request}} <-
           Phoenix.Token.verify(Endpoint, @consent_salt, proof, max_age: @consent_max_age),
         %{redirect_uris: uris} = client <- OAuth.get_client(request.client_id),
         true <- request.redirect_uri in uris do
      case decision do
        "allow" ->
          code = OAuth.approve(conn.assigns.current_scope, client, request)
          back_to_client(conn, request, code: code)

        "deny" ->
          back_to_client(conn, request, error: :access_denied)
      end
    else
      _ -> invalid_authorization(conn)
    end
  end

  def token(conn, _params) do
    params = conn.body_params

    with {:ok, client} <- authenticate_client(conn, params),
         {:ok, tokens} <- grant_tokens(client, params) do
      json(conn, tokens)
    else
      {:error, error} -> oauth_error(conn, error)
    end
  end

  def revoke(conn, _params) do
    params = conn.body_params

    with {:ok, client} <- authenticate_client(conn, params),
         {:ok, token} <- required(params, "token") do
      :ok = OAuth.revoke_token(client, token)
      send_resp(conn, 200, "")
    else
      {:error, error} -> oauth_error(conn, error)
    end
  end

  defp authorization_target(params) do
    with {:ok, id} <- required(params, "client_id"),
         {:ok, uri} <- required(params, "redirect_uri"),
         {:ok, state} <- required(params, "state"),
         true <- byte_size(state) <= 1024,
         %{redirect_uris: uris} = client <- OAuth.get_client(id),
         true <- uri in uris do
      {:ok, client,
       %{client_id: id, redirect_uri: uri, state: state, code_challenge: params["code_challenge"]}}
    end
  end

  defp authorization_scopes(params) do
    cond do
      params["response_type"] in [nil, ""] ->
        {:error, :invalid_request}

      params["response_type"] != "code" ->
        {:error, :unsupported_response_type}

      params["code_challenge_method"] != "S256" or
          not valid_challenge?(params["code_challenge"]) ->
        {:error, :invalid_request}

      true ->
        OAuth.parse_scopes(params["scope"])
    end
  end

  defp valid_challenge?(value) when is_binary(value),
    do: Regex.match?(~r/\A[A-Za-z0-9_-]{43}\z/, value)

  defp valid_challenge?(_value), do: false

  defp grant_tokens(client, %{"grant_type" => "authorization_code"} = params) do
    with {:ok, code} <- required(params, "code"),
         {:ok, verifier} <- required(params, "code_verifier") do
      OAuth.exchange_code(client, code, verifier, params["redirect_uri"])
    end
  end

  defp grant_tokens(client, %{"grant_type" => "refresh_token"} = params) do
    with {:ok, refresh_token} <- required(params, "refresh_token") do
      OAuth.refresh(client, refresh_token, params["scope"])
    end
  end

  defp grant_tokens(_client, params) do
    case required(params, "grant_type") do
      {:ok, _} -> {:error, :unsupported_grant_type}
      error -> error
    end
  end

  defp authenticate_client(conn, params) do
    case get_req_header(conn, "authorization") do
      [] ->
        OAuth.authenticate_client(params["client_id"], params["client_secret"])

      [header] ->
        if Map.has_key?(params, "client_id") or Map.has_key?(params, "client_secret") do
          {:error, :invalid_request}
        else
          authenticate_basic(header)
        end

      _ ->
        {:error, :invalid_request}
    end
  end

  defp authenticate_basic(header) do
    with [_, encoded] <- Regex.run(~r/\ABasic +([^ ]+)\z/i, header),
         {:ok, decoded} <- Base.decode64(encoded),
         [id, secret] <- :binary.split(decoded, ":") do
      OAuth.authenticate_client(URI.decode_www_form(id), URI.decode_www_form(secret))
    else
      _ -> {:error, :invalid_client}
    end
  end

  defp required(params, key) do
    case params[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, :invalid_request}
    end
  end

  defp user_id(conn), do: conn.assigns.current_scope.user.id

  defp invalid_authorization(conn), do: conn |> put_status(400) |> render(:invalid_authorization)

  defp back_to_client(conn, request, response) do
    query = URI.encode_query(response ++ [state: request.state, iss: Endpoint.url()])
    separator = if String.contains?(request.redirect_uri, "?"), do: "&", else: "?"

    conn
    |> put_status(:see_other)
    |> redirect(external: request.redirect_uri <> separator <> query)
  end

  defp oauth_error(conn, :invalid_client) do
    conn
    |> put_resp_header("www-authenticate", ~s(Basic realm="Argus OAuth"))
    |> put_status(:unauthorized)
    |> json(%{error: :invalid_client})
  end

  defp oauth_error(conn, error), do: conn |> put_status(:bad_request) |> json(%{error: error})
end
