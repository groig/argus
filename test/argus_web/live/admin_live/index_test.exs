defmodule ArgusWeb.AdminLive.IndexTest do
  use ArgusWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Argus.Accounts
  alias Argus.Accounts.Scope
  alias Argus.OAuth
  alias Argus.OAuth.Client
  alias Argus.Repo

  import Argus.AccountsFixtures
  import Swoosh.TestAssertions

  test "renders admin dashboard for global admins", %{conn: conn} do
    admin = admin_fixture()

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/admin")

    assert has_element?(view, "#admin-tabs")
    assert has_element?(view, "#admin-users")
    refute has_element?(view, "#admin-webhook-config")

    render_click(element(view, "#open-add-user-modal"))
    assert has_element?(view, "#add-user-form")

    render_click(element(view, "#add-user-modal-close"))
    refute has_element?(view, "#add-user-modal")

    render_click(element(view, "#open-team-modal"))
    assert has_element?(view, "#team-form")

    render_click(element(view, "#team-modal-close"))
    refute has_element?(view, "#team-modal")
  end

  test "renders system version details for global admins", %{conn: conn} do
    admin = admin_fixture()

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/admin?tab=system")

    assert has_element?(view, "#system-version")
    assert has_element?(view, "#system-app-version", to_string(Application.spec(:argus, :vsn)))
    assert has_element?(view, "#system-revision")
  end

  test "registers an OAuth client and displays the secret only after creation", %{conn: conn} do
    conn = log_in_user(conn, admin_fixture())
    {:ok, view, _html} = live(conn, ~p"/admin?tab=oauth")
    refute has_element?(view, "#new-oauth-client")

    oauth_form =
      form(view, "#oauth-client-form",
        oauth_client: %{
          name: "Switchboard",
          redirect_uris:
            "https://switchboard.example/connections/argus/callback\nhttps://staging.example/argus"
        }
      )

    result = render_submit(oauth_form)
    assert has_element?(view, "#new-oauth-client")
    doc = LazyHTML.from_fragment(result)

    assert [client_id] =
             doc
             |> LazyHTML.query("#copy-oauth-client-id")
             |> LazyHTML.attribute("data-copy-value")

    assert [secret] =
             doc
             |> LazyHTML.query("#copy-oauth-client-secret")
             |> LazyHTML.attribute("data-copy-value")

    assert {:ok, %Client{name: "Switchboard"} = client} =
             OAuth.authenticate_client(client_id, secret)

    assert client.secret_hash == :crypto.hash(:sha256, secret)

    assert client.redirect_uris == [
             "https://switchboard.example/connections/argus/callback",
             "https://staging.example/argus"
           ]

    assert {:ok, fresh_view, _html} = live(conn, ~p"/admin?tab=oauth")
    refute has_element?(fresh_view, "#new-oauth-client")
    render_click(element(view, "#dismiss-oauth-secret"))
    refute has_element?(view, "#new-oauth-client")
  end

  test "rejects invalid callback registrations", %{conn: conn} do
    admin = admin_fixture()
    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/admin?tab=oauth")

    render_submit(
      form(view, "#oauth-client-form",
        oauth_client: %{
          name: "Switchboard",
          redirect_uris: "https://client.example/callback#fragment"
        }
      )
    )

    refute has_element?(view, "#new-oauth-client")
    assert has_element?(view, "#oauth-client-form", "use absolute HTTPS URLs")
    assert Repo.aggregate(Client, :count) == 0
  end

  test "members and stale admin scopes cannot register OAuth clients", %{conn: conn} do
    member = user_fixture()
    admin = admin_fixture()
    attrs = %{name: "Switchboard", redirect_uris: ["https://client.example/callback"]}

    assert {:error, {:live_redirect, %{to: "/projects"}}} =
             conn |> log_in_user(member) |> live(~p"/admin?tab=oauth")

    assert {:error, :unauthorized} = OAuth.create_client(Scope.for_user(member), attrs)
    assert {:ok, _demoted} = Accounts.update_user_role(admin, :member)
    assert {:error, :unauthorized} = OAuth.create_client(Scope.for_user(admin), attrs)
    assert Repo.aggregate(Client, :count) == 0
  end

  test "redirects members away from the admin panel", %{conn: conn} do
    member = user_fixture()

    assert {:error, {:live_redirect, %{to: "/projects"}}} =
             conn
             |> log_in_user(member)
             |> live(~p"/admin")
  end

  test "an admin demoted while the panel is open can't keep acting from it", %{conn: conn} do
    admin = admin_fixture()
    email = unique_user_email()

    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/admin")
    render_click(element(view, "#open-add-user-modal"))

    {:ok, _demoted} = Accounts.update_user_role(admin, :member)

    assert {:error, {:live_redirect, %{to: "/projects"}}} =
             render_submit(element(view, "#add-user-form"), %{
               "user" => %{
                 "method" => "password",
                 "name" => "Backdoor Admin",
                 "email" => email,
                 "role" => "admin",
                 "password" => "backdoor-password",
                 "password_confirmation" => "backdoor-password",
                 "team_id" => "",
                 "team_role" => "member"
               }
             })

    refute Accounts.get_user_by_email(email)
  end

  test "resends a pending user's invitation from the user modal", %{conn: conn} do
    admin = admin_fixture()
    invitation = invitation_fixture(admin)
    pending_user = invitation.user
    old_token = invitation.token
    assert_email_sent(fn email -> email.text_body =~ old_token end)

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/admin")

    render_click(
      element(view, "button[phx-value-modal='user'][phx-value-id='#{pending_user.id}']")
    )

    render_click(element(view, "#resend-user-invitation-#{pending_user.id}"))

    assert Accounts.get_invitation_by_token(old_token) == nil
    new_invitation = Accounts.get_pending_invitation(user_scope_fixture(admin), pending_user)
    assert has_element?(view, "#user-invitation-copy[data-copy-value$='#{new_invitation.token}']")

    assert_email_sent(fn email ->
      email.subject == "You're invited to Argus" and
        Enum.any?(email.to, fn {_name, address} -> address == pending_user.email end) and
        email.text_body =~ "/invitations/"
    end)
  end

  test "deletes another user from the user modal", %{conn: conn} do
    admin = admin_fixture()
    member = user_fixture()

    {:ok, view, _html} =
      conn
      |> log_in_user(admin)
      |> live(~p"/admin")

    render_click(element(view, "button[phx-value-modal='user'][phx-value-id='#{member.id}']"))

    assert has_element?(view, "#delete-user-#{member.id}")

    render_click(element(view, "#delete-user-#{member.id}"))

    assert_raise Ecto.NoResultsError, fn -> Accounts.get_user!(member.id) end
    refute has_element?(view, "#delete-user-#{member.id}")
  end
end
