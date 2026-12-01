defmodule ArgusWeb.UserLive.SettingsTest do
  use ArgusWeb.ConnCase, async: true

  alias Argus.Accounts
  alias Argus.Accounts.Scope
  alias Argus.OAuth

  import Argus.AccountsFixtures
  import Argus.OAuthFixtures
  import Phoenix.LiveViewTest

  describe "settings page" do
    test "renders for authenticated users", %{conn: conn} do
      user = user_fixture()

      {:ok, _lv, html} =
        conn
        |> log_in_user(user)
        |> live(~p"/settings")

      assert html =~ "Your settings"
      assert html =~ ~s(id="profile-form")
      assert html =~ ~s(id="password-form")
    end

    test "redirects unauthenticated users to login", %{conn: conn} do
      assert {:error, redirect} = live(conn, ~p"/settings")
      assert {:redirect, %{to: path, flash: flash}} = redirect
      assert path == ~p"/login"
      assert %{"error" => "You must log in to access this page."} = flash
    end
  end

  test "lists scopes and last use, then revokes every family for the selected app", %{conn: conn} do
    user = user_fixture()
    scope = Scope.for_user(user)
    other_scope = Scope.for_user(user_fixture())
    {client, _} = oauth_client_fixture()
    {other_client, _} = oauth_client_fixture(%{name: "Other app"})

    read = oauth_tokens_fixture(scope, client, ["errors:read"])
    write = oauth_tokens_fixture(scope, client, ["errors:write"])
    other_user = oauth_tokens_fixture(other_scope, client, ["errors:read"])
    other_app = oauth_tokens_fixture(scope, other_client, ["errors:read"])
    assert {_, _, grant_id} = OAuth.authenticate_access(read.access_token)
    OAuth.record_api_use(grant_id)

    {:ok, view, _} = conn |> log_in_user(user) |> live(~p"/settings")
    row = "#connected_apps-#{client.id}"
    assert has_element?(view, row, "Switchboard")
    assert has_element?(view, "#{row} code", "errors:read")
    assert has_element?(view, "#{row} code", "errors:write")
    assert has_element?(view, row, "Último uso")

    view |> element("#revoke-connected_apps-#{client.id}") |> render_click()
    refute has_element?(view, row)
    assert has_element?(view, "#connected_apps-#{other_client.id}")
    refute OAuth.authenticate_access(read.access_token)
    refute OAuth.authenticate_access(write.access_token)
    assert {:error, :invalid_grant} = OAuth.refresh(client, read.refresh_token, nil)
    assert OAuth.authenticate_access(other_user.access_token)
    assert OAuth.authenticate_access(other_app.access_token)
  end

  describe "profile form" do
    setup %{conn: conn} do
      user = user_fixture()
      %{conn: log_in_user(conn, user), user: user}
    end

    test "updates the user profile", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      lv
      |> form("#profile-form", %{
        "user" => %{"name" => "Updated Name", "email" => "updated@example.com"}
      })
      |> render_submit()

      updated_user = Accounts.get_user!(user.id)
      assert updated_user.name == "Updated Name"
      assert updated_user.email == "updated@example.com"
    end
  end

  describe "password form" do
    setup %{conn: conn} do
      user = user_fixture()
      %{conn: log_in_user(conn, user), user: user}
    end

    test "updates the password through the trigger action flow", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      form =
        form(lv, "#password-form", %{
          "user" => %{
            "password" => "newpassword123",
            "password_confirmation" => "newpassword123"
          }
        })

      render_submit(form)
      updated_conn = follow_trigger_action(form, conn)

      assert redirected_to(updated_conn) == ~p"/projects"
      assert Accounts.get_user_by_email_and_password(user.email, "newpassword123")
    end

    test "renders validation errors for invalid passwords", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      html =
        lv
        |> element("#password-form")
        |> render_change(%{
          "user" => %{
            "password" => "short",
            "password_confirmation" => "different"
          }
        })

      assert html =~ "should be at least 8 character(s)"
      assert html =~ "does not match password"
    end
  end

  describe "API tokens" do
    setup %{conn: conn} do
      user = user_fixture()
      %{conn: log_in_user(conn, user), user: user}
    end

    test "creates a token, shows it once, and revokes it", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      refute has_element?(lv, "#new-api-token")

      lv
      |> form("#api-token-form", api_token: %{name: "Claude Code"})
      |> render_submit()

      assert has_element?(lv, "#new-api-token")
      assert [api_token] = Accounts.list_api_tokens(user)
      assert has_element?(lv, "#api_tokens-#{api_token.id}")

      lv |> element("#revoke-api_tokens-#{api_token.id}") |> render_click()

      refute has_element?(lv, "#api_tokens-#{api_token.id}")
      refute has_element?(lv, "#new-api-token")
      assert Accounts.list_api_tokens(user) == []
    end

    test "requires a name", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/settings")

      lv
      |> form("#api-token-form", api_token: %{name: "  "})
      |> render_submit()

      refute has_element?(lv, "#new-api-token")
      assert Accounts.list_api_tokens(user) == []
    end
  end
end
