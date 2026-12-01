defmodule ArgusWeb.Plugs.ApiAuth do
  @moduledoc """
  Authenticates agent API requests with personal API tokens or scoped OAuth access tokens.

  Both credentials assign `current_scope` for their owner.
  """

  import Plug.Conn

  alias Argus.Accounts
  alias Argus.Accounts.Scope
  alias Argus.OAuth
  alias ArgusWeb.Plugs.OAuthRequest

  def init(opts), do: opts

  def call(conn, _opts) do
    with [header] <- get_req_header(conn, "authorization"),
         [raw] <- Regex.run(~r/\ABearer +(.+)\z/i, header, capture: :all_but_first) do
      authenticate(conn, String.trim(raw))
    else
      _ -> unauthorized(conn)
    end
  end

  defp authenticate(conn, raw) do
    if OAuth.access_token?(raw) do
      authenticate_oauth(OAuthRequest.no_store(conn), raw)
    else
      case Accounts.get_user_by_api_token(raw) do
        nil -> unauthorized(conn)
        user -> assign(conn, :current_scope, Scope.for_user(user))
      end
    end
  end

  defp authenticate_oauth(conn, raw) do
    required_scope = if conn.method in ["GET", "HEAD"], do: "errors:read", else: "errors:write"

    case OAuth.authenticate_access(raw) do
      {user, scopes, grant_id} ->
        if required_scope in scopes do
          OAuth.record_api_use(grant_id)
          assign(conn, :current_scope, Scope.for_user(user))
        else
          conn
          |> put_resp_header(
            "www-authenticate",
            ~s(Bearer error="insufficient_scope", scope="#{required_scope}")
          )
          |> oauth_error(403, :insufficient_scope, %{scope: required_scope})
        end

      nil ->
        conn
        |> put_resp_header("www-authenticate", ~s(Bearer error="invalid_token"))
        |> oauth_error(401, :invalid_token, %{})
    end
  end

  defp oauth_error(conn, status, error, details) do
    conn
    |> put_status(status)
    |> Phoenix.Controller.json(Map.put(details, :error, error))
    |> halt()
  end

  defp unauthorized(conn) do
    conn
    |> put_resp_content_type("text/markdown")
    |> put_resp_header("www-authenticate", "Bearer")
    |> send_resp(
      :unauthorized,
      "# Unauthorized\n\nSend a personal API token or OAuth access token as `Authorization: Bearer <token>`. " <>
        "You can create a personal token under Settings → API tokens.\n"
    )
    |> halt()
  end
end
