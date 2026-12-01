defmodule ArgusWeb.Plugs.OAuthRequest do
  @moduledoc false
  import Plug.Conn

  alias Argus.OAuth.TokenRateLimiter

  @max_body 16_384
  @token_fields ~w(client_id client_secret grant_type code code_verifier redirect_uri refresh_token scope)
  @revoke_fields ~w(client_id client_secret token token_type_hint)

  def init(opts), do: opts

  def call(conn, _opts), do: dispatch(conn, Enum.map(conn.path_info, &URI.decode/1))

  defp dispatch(conn, ["oauth", "authorize"]) do
    conn
    |> no_store()
    |> put_resp_header("content-security-policy", "base-uri 'self'; frame-ancestors 'none';")
    |> put_resp_header("x-frame-options", "DENY")
    |> put_resp_header("referrer-policy", "no-referrer")
  end

  defp dispatch(%{method: "POST", remote_ip: ip} = conn, ["oauth", "token"]) do
    conn = no_store(conn)

    case TokenRateLimiter.check(ip) do
      :allow ->
        parse_form(conn, @token_fields)

      {:limited, seconds} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(seconds))
        |> fail(429, :temporarily_unavailable)
    end
  end

  defp dispatch(%{method: "POST"} = conn, ["oauth", "revoke"]) do
    conn |> no_store() |> parse_form(@revoke_fields)
  end

  defp dispatch(conn, [".well-known", "oauth-authorization-server"]) do
    no_store(conn)
  end

  defp dispatch(conn, _path), do: conn

  def no_store(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("pragma", "no-cache")
  end

  # OAuth uses flat form parameters. Plug's general decoder merges repeated keys.
  def decode_form(encoded, fields) do
    encoded
    |> URI.query_decoder()
    |> Enum.reduce_while({:ok, %{}}, fn {key, value}, {:ok, params} ->
      cond do
        key not in fields -> {:cont, {:ok, params}}
        Map.has_key?(params, key) -> {:halt, :error}
        not String.valid?(value) -> {:halt, :error}
        true -> {:cont, {:ok, Map.put(params, key, value)}}
      end
    end)
  end

  defp parse_form(conn, fields) do
    with [content_type] <- get_req_header(conn, "content-type"),
         {:ok, "application", "x-www-form-urlencoded", _} <-
           Plug.Conn.Utils.content_type(content_type) do
      case read_body(conn, length: @max_body, read_length: @max_body) do
        {:ok, raw, conn} when byte_size(raw) <= @max_body ->
          case decode_form(raw, fields) do
            {:ok, params} -> %{conn | body_params: params}
            :error -> fail(conn, 400, :invalid_request)
          end

        {:more, _raw, conn} ->
          fail(conn, 413, :invalid_request)

        _ ->
          fail(conn, 400, :invalid_request)
      end
    else
      _ -> fail(conn, 400, :invalid_request)
    end
  end

  defp fail(conn, status, error) do
    conn
    |> put_status(status)
    |> Phoenix.Controller.json(%{error: error})
    |> halt()
  end
end
