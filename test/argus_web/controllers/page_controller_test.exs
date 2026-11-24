defmodule ArgusWeb.PageControllerTest do
  use ArgusWeb.ConnCase

  test "GET /llms.txt serves the agent guide without authentication", %{conn: conn} do
    conn = get(conn, ~p"/llms.txt")

    assert get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]
    assert response(conn, 200) == File.read!("docs/llms.txt")
  end

  test "GET /", %{conn: conn} do
    conn = get(conn, ~p"/")
    response = html_response(conn, 200)
    assert response =~ "Welcome"
    assert response =~ ~s(href="/login")
    refute response =~ "Self-hosted Sentry-compatible ingestion"
  end

  test "GET / redirects signed-in users to the dashboard", %{conn: conn} do
    conn =
      conn
      |> log_in_user(Argus.AccountsFixtures.user_fixture())
      |> get(~p"/")

    assert redirected_to(conn) == ~p"/projects"
  end

  test "GET /users/register returns 404", %{conn: conn} do
    conn = get(conn, ~p"/users/register")
    assert response(conn, 404) == "Not found"
  end
end
