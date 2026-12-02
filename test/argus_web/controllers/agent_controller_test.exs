defmodule ArgusWeb.AgentControllerTest do
  use ArgusWeb.ConnCase, async: true

  alias Argus.Accounts
  alias Argus.Accounts.Scope
  alias Argus.OAuth

  import Argus.AccountsFixtures
  import Argus.OAuthFixtures
  import Argus.WorkspaceFixtures

  setup %{conn: conn} do
    %{user: user, project: project} = workspace_fixture(role: :member)
    {:ok, {token, _api_token}} = Accounts.create_api_token(user, %{"name" => "agent"})

    conn = put_req_header(conn, "authorization", "Bearer #{token}")
    %{conn: conn, user: user, project: project}
  end

  describe "OAuth access tokens" do
    test "read scope preserves project permissions and cannot resolve or ignore", %{
      user: user,
      project: project
    } do
      scope = Scope.for_user(user)
      {client, _secret} = oauth_client_fixture()
      issue = issue_fixture(project)
      other_project = project_fixture(team_fixture())
      conn = bearer(oauth_tokens_fixture(scope, client, ["errors:read"]).access_token)
      assert response(get(conn, ~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}"), 200)
      assert response(get(conn, ~p"/api/v1/projects/#{other_project.slug}/issues"), 404)
      assert [%{last_used_at: %DateTime{}}] = OAuth.list_connected_apps(scope)

      for path <- [
            ~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/resolve",
            ~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/ignore"
          ] do
        response = post(conn, path)

        assert json_response(response, 403) == %{
                 "error" => "insufficient_scope",
                 "scope" => "errors:write"
               }

        assert get_resp_header(response, "www-authenticate") ==
                 [~s(Bearer error="insufficient_scope", scope="errors:write")]

        assert get_resp_header(response, "cache-control") == ["no-store"]
      end

      assert Argus.Projects.get_error_event(project, issue.id).status == :unresolved
    end

    test "write scope can resolve in the user's project and cannot read or bypass membership", %{
      user: user,
      project: project
    } do
      {client, _secret} = oauth_client_fixture()
      scope = Scope.for_user(user)
      issue = issue_fixture(project)
      other_project = project_fixture(team_fixture())
      other_issue = issue_fixture(other_project)
      conn = bearer(oauth_tokens_fixture(scope, client, ["errors:write"]).access_token)

      assert json_response(get(conn, ~p"/api/v1/me"), 403) ==
               %{"error" => "insufficient_scope", "scope" => "errors:read"}

      assert response(
               post(
                 conn,
                 ~p"/api/v1/projects/#{other_project.slug}/issues/#{other_issue.id}/resolve"
               ),
               404
             )

      assert response(
               post(conn, ~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/resolve"),
               200
             )

      assert Argus.Projects.get_error_event(project, issue.id).status == :resolved

      assert :ok = OAuth.revoke_connected_app(scope, client.id)

      assert json_response(
               post(conn, ~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/resolve"),
               401
             ) ==
               %{"error" => "invalid_token"}
    end
  end

  defp bearer(token), do: put_req_header(build_conn(), "authorization", "Bearer #{token}")

  describe "authentication" do
    test "rejects requests without a token" do
      conn = get(build_conn(), ~p"/api/v1/projects")

      assert conn.status == 401
      assert get_resp_header(conn, "www-authenticate") == ["Bearer"]
    end

    test "rejects unknown and revoked tokens", %{user: user} do
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer argus_nope")
        |> get(~p"/api/v1/projects")

      assert conn.status == 401

      {:ok, {token, api_token}} = Accounts.create_api_token(user, %{"name" => "temp"})
      :ok = Accounts.delete_api_token(user, api_token.id)

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> get(~p"/api/v1/projects")

      assert conn.status == 401
    end
  end

  test "index documents the endpoints", %{conn: conn} do
    conn = get(conn, ~p"/api/v1")

    assert response_content_type(conn, :markdown) =~ "text/markdown"
    assert response(conn, 200) =~ "/api/v1/projects/:slug/issues"
    assert response(conn, 200) =~ "/api/v1/projects/:slug/issues/:id/ignore"
    assert response(conn, 200) =~ "/api/v1/me"
  end

  test "me shows who the token belongs to", %{conn: conn, user: user} do
    body = conn |> get(~p"/api/v1/me") |> response(200)

    assert body =~ "Email: #{user.email}"
    assert body =~ "Role: member"
    assert body =~ ~r/^Teams: (?!none).+$/m
    refute body =~ "every project"
  end

  test "me requires a token" do
    assert build_conn() |> get(~p"/api/v1/me") |> response(401)
  end

  test "lists only projects the user can access", %{conn: conn, project: project} do
    other_project = project_fixture(team_fixture(), %{"name" => "Hidden"})

    body = conn |> get(~p"/api/v1/projects") |> response(200)

    assert body =~ project.slug
    refute body =~ other_project.slug
  end

  test "returns 404 for projects outside the user's teams", %{conn: conn} do
    other_project = project_fixture(team_fixture())

    conn = get(conn, ~p"/api/v1/projects/#{other_project.slug}/issues")

    assert response(conn, 404) =~ "Project not found"
  end

  describe "issues" do
    test "lists unresolved issues with pagination links", %{conn: conn, project: project} do
      for n <- 1..3 do
        issue_fixture(project, %{fingerprint: "fp-#{n}", title: "Boom #{n}"})
      end

      body =
        conn
        |> get(~p"/api/v1/projects/#{project.slug}/issues?per_page=2")
        |> response(200)

      assert body =~ "| ID | Title |"
      assert body =~ "Page 1 of 2 (3 issues)"
      assert body =~ "Next: "
      assert body =~ "page=2"
      assert body =~ "per_page=2"
    end

    test "full=true includes each issue's full text", %{conn: conn, project: project} do
      issue_fixture(project, %{title: "RuntimeError: full text"})

      body =
        conn
        |> get(~p"/api/v1/projects/#{project.slug}/issues?full=true")
        |> response(200)

      assert body =~ "Argus Issue"
      assert body =~ "Title: RuntimeError: full text"
      assert body =~ "Selected Event"
    end

    test "filters by status", %{conn: conn, project: project} do
      issue_fixture(project, %{fingerprint: "fp-open", title: "Open one"})
      issue_fixture(project, %{fingerprint: "fp-done", title: "Done one", status: :resolved})

      body =
        conn
        |> get(~p"/api/v1/projects/#{project.slug}/issues?status=resolved")
        |> response(200)

      assert body =~ "Done one"
      refute body =~ "Open one"
    end

    test "shows the full issue text", %{conn: conn, project: project} do
      issue = issue_fixture(project)

      body =
        conn
        |> get(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}")
        |> response(200)

      assert body =~ "Title: #{issue.title}"
      assert body =~ "Exception 1: RuntimeError"
      assert body =~ "/api/v1/projects/#{project.slug}/issues/#{issue.id}/occurrences"
    end

    test "returns 404 for unknown or malformed issue ids", %{conn: conn, project: project} do
      assert conn |> get(~p"/api/v1/projects/#{project.slug}/issues/999999") |> response(404)
      assert conn |> get(~p"/api/v1/projects/#{project.slug}/issues/abc") |> response(404)
    end
  end

  describe "occurrences" do
    setup %{project: project} do
      issue = issue_fixture(project)
      _ = issue_fixture(project)
      _ = issue_fixture(project)

      %{issue: issue}
    end

    test "pages through occurrences", %{conn: conn, project: project, issue: issue} do
      body =
        conn
        |> get(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/occurrences?per_page=2")
        |> response(200)

      assert body =~ "| ID | Timestamp |"
      assert body =~ "Page 1 of 2 (3 occurrences)"

      body =
        conn
        |> get(
          ~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/occurrences?per_page=2&page=2"
        )
        |> response(200)

      assert body =~ "Page 2 of 2 (3 occurrences)"
      assert body =~ "Previous: "
    end

    test "full=true renders every occurrence", %{conn: conn, project: project, issue: issue} do
      body =
        conn
        |> get(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/occurrences?full=true")
        |> response(200)

      assert length(String.split(body, "Selected Event")) == 4
    end

    test "shows a single occurrence", %{conn: conn, project: project, issue: issue} do
      {[occurrence | _], _} = Argus.Projects.list_occurrences(issue, 1, 1)

      body =
        conn
        |> get(
          ~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/occurrences/#{occurrence.id}"
        )
        |> response(200)

      assert body =~ "Event ID: #{occurrence.event_id}"

      assert conn
             |> get(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/occurrences/999999")
             |> response(404)
    end
  end

  describe "resolve" do
    test "resolves an issue", %{conn: conn, project: project} do
      issue = issue_fixture(project)

      body =
        conn
        |> post(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/resolve")
        |> response(200)

      assert body =~ "is now resolved"
      assert Argus.Repo.reload!(issue).status == :resolved
    end

    test "succeeds for an already resolved issue", %{conn: conn, project: project} do
      issue = issue_fixture(project, %{status: :resolved})

      body =
        conn
        |> post(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/resolve")
        |> response(200)

      assert body =~ "was already resolved"
    end

    test "returns 404 for unknown issues and inaccessible projects", %{
      conn: conn,
      project: project
    } do
      other_issue = issue_fixture(project_fixture(team_fixture()))

      assert conn
             |> post(~p"/api/v1/projects/#{project.slug}/issues/999999/resolve")
             |> response(404)

      assert conn
             |> post(
               ~p"/api/v1/projects/#{other_issue.project.slug}/issues/#{other_issue.id}/resolve"
             )
             |> response(404)

      assert Argus.Repo.reload!(other_issue).status == :unresolved
    end

    test "requires a token", %{project: project} do
      issue = issue_fixture(project)

      assert build_conn()
             |> post(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/resolve")
             |> response(401)

      assert Argus.Repo.reload!(issue).status == :unresolved
    end
  end

  describe "bulk resolve" do
    defp days_ago(days), do: DateTime.add(DateTime.utc_now(:second), -days, :day)

    defp stale_issue(project, name, attrs \\ %{}) do
      issue_fixture(
        project,
        Map.merge(
          %{fingerprint: "fp-#{name}", title: "Error #{name}", last_seen_at: days_ago(20)},
          attrs
        )
      )
    end

    defp bulk_resolve(conn, project, body) do
      conn
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/v1/projects/#{project.slug}/issues/resolve", Jason.encode!(body))
    end

    defp issue_status(issue), do: Argus.Repo.reload!(issue).status

    test "dry run reports what would be resolved without changing anything", %{
      conn: conn,
      project: project
    } do
      old = stale_issue(project, "old")
      older = stale_issue(project, "older", %{last_seen_at: days_ago(30)})
      recent = stale_issue(project, "recent", %{last_seen_at: days_ago(2)})

      body =
        conn
        |> bulk_resolve(project, %{last_seen_before: days_ago(14), dry_run: true})
        |> response(200)

      assert body =~ "# Dry run"
      assert body =~ "Dry run: yes"
      assert body =~ "Matched: 2"
      assert body =~ "Resolved: 0"
      assert body =~ "Remaining: 0"
      assert body =~ "| #{older.id} | Error older |"
      assert body =~ "| #{old.id} | Error old |"
      refute body =~ "Error recent"
      # Oldest activity first.
      assert :binary.match(body, "Error older") < :binary.match(body, "Error old |")

      assert Enum.map([old, older, recent], &issue_status/1) == [
               :unresolved,
               :unresolved,
               :unresolved
             ]
    end

    test "resolves unresolved issues last seen before a date", %{conn: conn, project: project} do
      old = stale_issue(project, "old")
      recent = stale_issue(project, "recent", %{last_seen_at: days_ago(2)})
      ignored = stale_issue(project, "ignored", %{status: :ignored})
      already = stale_issue(project, "already", %{status: :resolved})

      body =
        conn
        |> bulk_resolve(project, %{last_seen_before: Date.to_iso8601(Date.utc_today())})
        |> response(400)

      assert body =~ "at least 1 day ago"

      cutoff = days_ago(14) |> DateTime.to_date() |> Date.to_iso8601()
      body = conn |> bulk_resolve(project, %{last_seen_before: cutoff}) |> response(200)

      assert body =~ "# Issues resolved"
      assert body =~ "Matched: 1"
      assert body =~ "Resolved: 1"
      assert body =~ "reopen automatically"
      refute body =~ "Skipped ids"
      assert issue_status(old) == :resolved
      assert issue_status(recent) == :unresolved
      assert issue_status(ignored) == :ignored
      assert issue_status(already) == :resolved
    end

    test "resolves exactly the given ids and lists the skipped ones", %{
      conn: conn,
      project: project
    } do
      one = stale_issue(project, "one", %{last_seen_at: days_ago(0)})
      two = stale_issue(project, "two")
      untouched = stale_issue(project, "untouched")
      ignored = stale_issue(project, "ignored", %{status: :ignored})
      foreign = issue_fixture(project_fixture(team_fixture()))

      body =
        conn
        |> bulk_resolve(project, %{ids: [one.id, "#{two.id}", ignored.id, foreign.id, 999_999]})
        |> response(200)

      assert body =~ "Resolved: 2"
      assert body =~ "Skipped ids: #{ignored.id}, #{foreign.id}, 999999"
      assert issue_status(one) == :resolved
      assert issue_status(two) == :resolved
      assert issue_status(untouched) == :unresolved
      assert issue_status(ignored) == :ignored
      assert issue_status(foreign) == :unresolved
    end

    test "with ids and a date, resolves only issues matching both", %{
      conn: conn,
      project: project
    } do
      old = stale_issue(project, "old")
      recent = stale_issue(project, "recent", %{last_seen_at: days_ago(2)})
      other_old = stale_issue(project, "other-old")

      body =
        conn
        |> bulk_resolve(project, %{ids: [old.id, recent.id], last_seen_before: days_ago(7)})
        |> response(200)

      assert body =~ "Resolved: 1"
      assert body =~ "Skipped ids: #{recent.id}"
      assert issue_status(old) == :resolved
      assert issue_status(recent) == :unresolved
      assert issue_status(other_old) == :unresolved
    end

    test "refuses missing, invalid, future or too recent selectors", %{
      conn: conn,
      project: project
    } do
      issue = stale_issue(project, "old")

      for {body, message} <- [
            {%{}, "and/or `ids`"},
            {%{dry_run: true}, "and/or `ids`"},
            {%{last_seen_before: "last tuesday"}, "ISO 8601"},
            {%{last_seen_before: DateTime.add(DateTime.utc_now(), 3600)}, "in the future"},
            {%{last_seen_before: days_ago(0) |> DateTime.add(-3600)}, "at least 1 day ago"},
            {%{ids: []}, "`ids` is empty"},
            {%{ids: ["abc"]}, "positive integer"},
            {%{ids: "1,2"}, "positive integer"},
            {%{ids: Enum.to_list(1..501)}, "at most 500"},
            {%{ids: [issue.id], dry_run: "maybe"}, "`dry_run`"}
          ] do
        assert conn |> bulk_resolve(project, body) |> response(400) =~ message
      end

      assert issue_status(issue) == :unresolved
    end

    test "returns 404 for projects the token can't see", %{conn: conn} do
      foreign = issue_fixture(project_fixture(team_fixture()), %{last_seen_at: days_ago(20)})

      assert conn
             |> bulk_resolve(foreign.project, %{last_seen_before: days_ago(14)})
             |> response(404)

      assert issue_status(foreign) == :unresolved
    end

    test "needs the errors:write scope for OAuth tokens", %{user: user, project: project} do
      issue = stale_issue(project, "old")
      {client, _secret} = oauth_client_fixture()
      tokens = oauth_tokens_fixture(Scope.for_user(user), client, ["errors:read"])

      assert tokens.access_token
             |> bearer()
             |> bulk_resolve(project, %{ids: [issue.id]})
             |> json_response(403) == %{
               "error" => "insufficient_scope",
               "scope" => "errors:write"
             }

      assert issue_status(issue) == :unresolved

      tokens = oauth_tokens_fixture(Scope.for_user(user), client, ["errors:write"])

      assert tokens.access_token
             |> bearer()
             |> bulk_resolve(project, %{ids: [issue.id]})
             |> response(200) =~ "Resolved: 1"

      assert issue_status(issue) == :resolved
    end

    test "requires a token", %{project: project} do
      issue = stale_issue(project, "old")
      assert build_conn() |> bulk_resolve(project, %{ids: [issue.id]}) |> response(401)
      assert issue_status(issue) == :unresolved
    end

    test "is listed in the API index", %{conn: conn} do
      assert conn |> get(~p"/api/v1/") |> response(200) =~ "/issues/resolve` — resolve many"
    end
  end

  describe "ignore" do
    test "ignores an issue", %{conn: conn, project: project} do
      issue = issue_fixture(project)

      body =
        conn
        |> post(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/ignore")
        |> response(200)

      assert body =~ "is now ignored"
      assert body =~ "stays ignored if a new event arrives"
      assert Argus.Repo.reload!(issue).status == :ignored
    end

    test "succeeds for an already ignored issue", %{conn: conn, project: project} do
      issue = issue_fixture(project, %{status: :ignored})

      body =
        conn
        |> post(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/ignore")
        |> response(200)

      assert body =~ "was already ignored"
      assert Argus.Repo.reload!(issue).status == :ignored
    end

    test "returns 404 for unknown issues and inaccessible projects", %{
      conn: conn,
      project: project
    } do
      other_issue = issue_fixture(project_fixture(team_fixture()))

      assert conn
             |> post(~p"/api/v1/projects/#{project.slug}/issues/999999/ignore")
             |> response(404)

      assert conn
             |> post(~p"/api/v1/projects/#{project.slug}/issues/abc/ignore")
             |> response(404)

      assert conn
             |> post(
               ~p"/api/v1/projects/#{other_issue.project.slug}/issues/#{other_issue.id}/ignore"
             )
             |> response(404)

      assert Argus.Repo.reload!(other_issue).status == :unresolved
    end

    test "requires a token", %{project: project} do
      issue = issue_fixture(project)

      assert build_conn()
             |> post(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/ignore")
             |> response(401)

      assert Argus.Repo.reload!(issue).status == :unresolved
    end
  end

  test "admins can read any project" do
    admin = admin_fixture()
    project = project_fixture(team_fixture())
    {:ok, {token, _}} = Accounts.create_api_token(admin, %{"name" => "admin"})

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get(~p"/api/v1/projects/#{project.slug}/issues")

    assert response(conn, 200) =~ "# Issues"
  end

  test "me lists an admin's own teams, not every team" do
    admin = admin_fixture()
    team_fixture(%{name: "Not a member"})
    {:ok, {token, _}} = Accounts.create_api_token(admin, %{"name" => "admin"})

    body =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get(~p"/api/v1/me")
      |> response(200)

    assert body =~ "Role: admin"
    assert body =~ "Teams: none"
    assert body =~ "every project"
  end
end
