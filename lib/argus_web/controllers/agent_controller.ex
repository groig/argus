defmodule ArgusWeb.AgentController do
  @moduledoc """
  Markdown API meant for agents.

  Every response is `text/markdown` and links to the next useful request, so an agent can start at
  `/api/v1` and navigate from there. Access matches the token owner's access in the web UI. The
  only writes are resolving and ignoring issues.
  """

  use ArgusWeb, :controller

  alias Argus.Projects
  alias Argus.Teams
  alias ArgusWeb.IssueText

  @issue_page %{default: 25, max: 100, full_default: 10, full_max: 25}
  @occurrence_page %{default: 20, max: 100, full_default: 5, full_max: 20}
  @bulk_resolve_limit 1000
  @bulk_resolve_max_ids 500
  @bulk_resolve_sample 20

  def index(conn, _params) do
    markdown(conn, """
    # Argus agent API

    Every response is Markdown. Authenticate with `Authorization: Bearer <token>`. Everything is read-only except resolving or ignoring issues.

    ## Endpoints

    - `GET #{url(~p"/api/v1/me")}` — who the token belongs to: email, name, role and teams
    - `GET #{url(~p"/api/v1/projects")}` — projects you can access
    - `GET #{url(~p"/api/v1/projects/:slug/issues")}` — issues of a project, newest activity first
      - `status`: `unresolved` (default), `resolved`, `ignored`, `all`
      - `level`: `error`, `warning`, `info`, `all` (default)
      - `q`: search in issue titles
      - `page`, `per_page` (default #{@issue_page.default}, max #{@issue_page.max})
      - `full=true`: include each issue's full text (latest occurrence); `per_page` defaults to #{@issue_page.full_default}, max #{@issue_page.full_max}
    - `GET #{url(~p"/api/v1/projects/:slug/issues/:id")}` — full issue text with the latest occurrence, same as the "Copy issue" button
      - `frames`: `in_app` (default) or `all`
    - `POST #{url(~p"/api/v1/projects/:slug/issues/:id/resolve")}` — mark an issue as resolved; it reopens if it happens again
    - `POST #{url(~p"/api/v1/projects/:slug/issues/resolve")}` — resolve many unresolved issues at once (JSON body); resolved and ignored issues are not touched, and each one reopens if it happens again
      - `last_seen_before`: ISO 8601 date or datetime (UTC if no offset), at least 1 day ago; resolves issues whose last event is older
      - `ids`: list of issue ids (max #{@bulk_resolve_max_ids}); with `last_seen_before` too, an issue must match both
      - `dry_run`: `true` shows what would be resolved without changing anything (default `false`)
      - at most #{@bulk_resolve_limit} issues per call, oldest activity first; `Remaining:` says how many more matched
      - notifications: with `last_seen_before`, one summary for the call (email + project webhook, event `issues_bulk_resolved`); with `ids` only, one per issue; none on a dry run
    - `POST #{url(~p"/api/v1/projects/:slug/issues/:id/ignore")}` — mark an issue as ignored; it stays ignored if it happens again
    - `GET #{url(~p"/api/v1/projects/:slug/issues/:id/occurrences")}` — occurrences of an issue, newest first
      - `page`, `per_page` (default #{@occurrence_page.default}, max #{@occurrence_page.max})
      - `full=true`: include each occurrence's full text; `per_page` defaults to #{@occurrence_page.full_default}, max #{@occurrence_page.full_max}
      - `frames`: `in_app` (default) or `all`
    - `GET #{url(~p"/api/v1/projects/:slug/issues/:id/occurrences/:occurrence_id")}` — full text of one occurrence
      - `frames`: `in_app` (default) or `all`
    """)
  end

  def me(conn, _params) do
    user = conn.assigns.current_scope.user
    # The teams the user is a member of; admins can also read every other team's projects.
    teams = Teams.list_teams_for_user(%{user | role: :member})

    markdown(conn, [
      "# You",
      Enum.join(
        [
          "Email: #{cell(user.email)}",
          "Name: #{cell(user.name || "")}",
          "Role: #{user.role}",
          "Teams: #{if teams == [], do: "none", else: Enum.map_join(teams, ", ", &cell(&1.name))}"
        ],
        "\n"
      ),
      if(user.role == :admin,
        do: "As an admin you can read every project.",
        else: "You can read the projects of your teams."
      )
    ])
  end

  def projects(conn, _params) do
    projects = Projects.list_all_projects_for_user(conn.assigns.current_scope.user)
    stats = Projects.project_stats(projects)

    rows =
      Enum.map(projects, fn project ->
        project_stats = Map.get(stats, project.id, %{})

        "| #{cell(project.name)} | `#{project.slug}` | #{cell(project.team.name)} | " <>
          "#{Map.get(project_stats, :unresolved_count, "-")} | " <>
          "#{url(~p"/api/v1/projects/#{project.slug}/issues")} |"
      end)

    markdown(conn, [
      "# Projects",
      if(rows == [],
        do: "No projects.",
        else:
          Enum.join(
            ["| Name | Slug | Team | Unresolved | Issues |", "|---|---|---|---|---|" | rows],
            "\n"
          )
      )
    ])
  end

  def issues(conn, %{"slug" => slug} = params) do
    with {:ok, project} <- fetch_project(conn, slug) do
      full? = full?(params)
      per_page = per_page(params, @issue_page, full?)

      filters = %{
        "status" => Map.get(params, "status", "unresolved"),
        "level" => Map.get(params, "level", "all"),
        "search" => Map.get(params, "q", "")
      }

      result = Projects.paginate_error_events(project, filters, page(params), per_page)
      frame_mode = frame_mode(params)

      body =
        cond do
          result.entries == [] ->
            "No issues match."

          full? ->
            result.entries
            |> Enum.map(&full_issue_text(project, &1, frame_mode))
            |> Enum.join("\n\n---\n\n")

          true ->
            issue_table(project, result.entries)
        end

      markdown(conn, [
        "# Issues — #{project.name}",
        "Filters: status=#{filters["status"]}, level=#{filters["level"]}" <>
          if(filters["search"] != "", do: ", q=#{filters["search"]}", else: ""),
        body,
        pagination(
          ~p"/api/v1/projects/#{project.slug}/issues",
          params,
          result.page,
          result.total_pages,
          result.total_count,
          "issues"
        )
      ])
    else
      {:error, conn} -> conn
    end
  end

  def issue(conn, %{"slug" => slug, "id" => id} = params) do
    with {:ok, project} <- fetch_project(conn, slug),
         {:ok, issue} <- fetch_issue(project, id) do
      markdown(conn, [
        full_issue_text(project, issue, frame_mode(params)),
        "---\n\nMore occurrences: #{url(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/occurrences")}"
      ])
    else
      {:error, conn} -> conn
      :issue_not_found -> not_found(conn, "Issue not found.")
    end
  end

  def resolve(conn, %{"slug" => slug, "id" => id}) do
    with {:ok, project} <- fetch_project(conn, slug),
         {:ok, issue} <- fetch_issue(project, id),
         {:ok, resolved} <-
           Projects.update_error_event_status(conn.assigns.current_scope.user, issue, :resolved) do
      message =
        if issue.status == :resolved,
          do: "Issue #{issue.id} was already resolved.",
          else: "Issue #{issue.id} is now resolved."

      markdown(conn, [
        "# Issue resolved",
        "#{message} It reopens automatically if a new event arrives.",
        "Title: #{resolved.title}",
        "Issue: #{url(~p"/api/v1/projects/#{project.slug}/issues/#{resolved.id}")}"
      ])
    else
      {:error, %Plug.Conn{} = conn} -> conn
      :issue_not_found -> not_found(conn, "Issue not found.")
      {:error, _changeset} -> unprocessable(conn, "The issue could not be resolved.")
    end
  end

  def bulk_resolve(conn, %{"slug" => slug} = params) do
    with {:ok, project} <- fetch_project(conn, slug),
         {:ok, criteria} <- bulk_criteria(params),
         {:ok, dry_run?} <- parse_dry_run(Map.get(params, "dry_run")) do
      {:ok, %{issues: issues, remaining: remaining}} =
        Projects.resolve_matching_issues(project, criteria,
          actor: conn.assigns.current_scope.user,
          dry_run: dry_run?,
          limit: @bulk_resolve_limit
        )

      matched = length(issues)
      skipped_ids = skipped_ids(criteria, issues)

      markdown(conn, [
        if(dry_run?, do: "# Dry run: issues that would be resolved", else: "# Issues resolved"),
        Enum.join(
          [
            "Project: #{cell(project.name)} (`#{project.slug}`)",
            "Selection: #{selection_text(criteria)}",
            "Dry run: #{if dry_run?, do: "yes", else: "no"}",
            "Matched: #{matched}",
            "Resolved: #{if dry_run?, do: 0, else: matched}",
            "Remaining: #{remaining}"
          ] ++
            if(skipped_ids == nil,
              do: [],
              else: [
                "Skipped ids: #{if skipped_ids == [], do: "none", else: Enum.join(skipped_ids, ", ")}"
              ]
            ),
          "\n"
        ),
        bulk_resolve_note(dry_run?, matched, remaining, skipped_ids),
        if(issues == [],
          do: "No unresolved issues match.",
          else: bulk_sample_table(project, issues)
        )
      ])
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:bad_request, message} -> bad_request(conn, message)
    end
  end

  def ignore(conn, %{"slug" => slug, "id" => id}) do
    with {:ok, project} <- fetch_project(conn, slug),
         {:ok, issue} <- fetch_issue(project, id),
         {:ok, ignored} <-
           Projects.update_error_event_status(conn.assigns.current_scope.user, issue, :ignored) do
      message =
        if issue.status == :ignored,
          do: "Issue #{issue.id} was already ignored.",
          else: "Issue #{issue.id} is now ignored."

      markdown(conn, [
        "# Issue ignored",
        "#{message} It stays ignored if a new event arrives.",
        "Title: #{ignored.title}",
        "Issue: #{url(~p"/api/v1/projects/#{project.slug}/issues/#{ignored.id}")}"
      ])
    else
      {:error, %Plug.Conn{} = conn} -> conn
      :issue_not_found -> not_found(conn, "Issue not found.")
      {:error, _changeset} -> unprocessable(conn, "The issue could not be ignored.")
    end
  end

  def occurrences(conn, %{"slug" => slug, "id" => id} = params) do
    with {:ok, project} <- fetch_project(conn, slug),
         {:ok, issue} <- fetch_issue(project, id) do
      full? = full?(params)
      per_page = per_page(params, @occurrence_page, full?)
      {occurrences, total_count} = Projects.list_occurrences(issue, page(params), per_page)
      total_pages = max(div(total_count + per_page - 1, per_page), 1)
      frame_mode = frame_mode(params)

      body =
        cond do
          occurrences == [] ->
            "No occurrences on this page."

          full? ->
            occurrences
            |> Enum.map(&IssueText.issue_copy_text(project, issue, &1, frame_mode))
            |> Enum.join("\n\n---\n\n")

          true ->
            occurrence_table(project, issue, occurrences)
        end

      markdown(conn, [
        "# Occurrences — #{issue.title}",
        "Issue: #{url(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}")}",
        body,
        pagination(
          ~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/occurrences",
          params,
          min(page(params), total_pages),
          total_pages,
          total_count,
          "occurrences"
        )
      ])
    else
      {:error, conn} -> conn
      :issue_not_found -> not_found(conn, "Issue not found.")
    end
  end

  def occurrence(conn, %{"slug" => slug, "id" => id, "occurrence_id" => occurrence_id} = params) do
    with {:ok, project} <- fetch_project(conn, slug),
         {:ok, issue} <- fetch_issue(project, id),
         {:ok, occurrence_id} <- parse_id(occurrence_id),
         %{} = occurrence <- Projects.get_occurrence(issue, occurrence_id) do
      markdown(conn, IssueText.issue_copy_text(project, issue, occurrence, frame_mode(params)))
    else
      {:error, conn} -> conn
      :issue_not_found -> not_found(conn, "Issue not found.")
      _ -> not_found(conn, "Occurrence not found.")
    end
  end

  defp bulk_criteria(params) do
    with {:ok, before} <- parse_last_seen_before(Map.get(params, "last_seen_before")),
         {:ok, ids} <- parse_ids(Map.get(params, "ids")) do
      if before == nil and ids == nil do
        {:bad_request,
         "Send `last_seen_before` (ISO 8601 date or datetime) and/or `ids` (list of issue ids)."}
      else
        {:ok, %{last_seen_before: before, ids: ids}}
      end
    end
  end

  defp parse_last_seen_before(value) when value in [nil, ""], do: {:ok, nil}

  defp parse_last_seen_before(value) when is_binary(value) do
    case parse_datetime(String.trim(value)) do
      {:ok, before} ->
        now = DateTime.utc_now(:second)

        cond do
          DateTime.after?(before, now) ->
            {:bad_request, "`last_seen_before` is in the future. Nothing was resolved."}

          DateTime.after?(before, DateTime.add(now, -1, :day)) ->
            {:bad_request,
             "`last_seen_before` must be at least 1 day ago, to avoid resolving issues that are " <>
               "still firing. Nothing was resolved."}

          true ->
            {:ok, before}
        end

      :error ->
        {:bad_request,
         "`last_seen_before` must be an ISO 8601 date or datetime, e.g. `2026-11-18` or " <>
           "`2026-11-18T00:00:00Z`."}
    end
  end

  defp parse_last_seen_before(_value),
    do: {:bad_request, "`last_seen_before` must be an ISO 8601 date or datetime string."}

  # Datetimes without an offset and plain dates (midnight) are read as UTC.
  defp parse_datetime(value) do
    with {:error, _} <- DateTime.from_iso8601(value),
         {:error, _} <- naive_as_utc(value),
         {:error, _} <- date_as_utc(value) do
      :error
    else
      {:ok, %DateTime{} = datetime, _offset} -> {:ok, DateTime.truncate(datetime, :second)}
      {:ok, %DateTime{} = datetime} -> {:ok, datetime}
    end
  end

  defp naive_as_utc(value) do
    with {:ok, naive} <- NaiveDateTime.from_iso8601(value) do
      {:ok, naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second)}
    end
  end

  defp date_as_utc(value) do
    with {:ok, date} <- Date.from_iso8601(value) do
      DateTime.new(date, ~T[00:00:00], "Etc/UTC")
    end
  end

  defp parse_ids(nil), do: {:ok, nil}

  defp parse_ids([]), do: {:bad_request, "`ids` is empty."}

  defp parse_ids(ids) when is_list(ids) and length(ids) > @bulk_resolve_max_ids,
    do: {:bad_request, "`ids` takes at most #{@bulk_resolve_max_ids} ids per call."}

  defp parse_ids(ids) when is_list(ids) do
    parsed = Enum.map(ids, &parse_bulk_id/1)

    if Enum.all?(parsed, &is_integer/1),
      do: {:ok, Enum.uniq(parsed)},
      else: {:bad_request, "`ids` must be a list of positive integer issue ids."}
  end

  defp parse_ids(_ids),
    do: {:bad_request, "`ids` must be a list of positive integer issue ids."}

  defp parse_bulk_id(id) when is_integer(id) and id > 0, do: id

  defp parse_bulk_id(id) when is_binary(id) do
    case parse_id(id) do
      {:ok, int} -> int
      :error -> nil
    end
  end

  defp parse_bulk_id(_id), do: nil

  defp parse_dry_run(value) when value in [nil, false, "false", "0"], do: {:ok, false}
  defp parse_dry_run(value) when value in [true, "true", "1"], do: {:ok, true}
  defp parse_dry_run(_value), do: {:bad_request, "`dry_run` must be `true` or `false`."}

  defp selection_text(%{last_seen_before: before, ids: ids}) do
    [
      "unresolved issues",
      before && "last seen before #{IssueText.format_datetime(before)}",
      ids && "#{if before, do: "and ", else: ""}among #{length(ids)} given ids"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  defp skipped_ids(%{ids: nil}, _issues), do: nil

  defp skipped_ids(%{ids: ids}, issues) do
    matched = MapSet.new(issues, & &1.id)
    Enum.reject(ids, &MapSet.member?(matched, &1))
  end

  defp bulk_resolve_note(dry_run?, matched, remaining, skipped_ids) do
    [
      if(dry_run?,
        do:
          "Nothing was changed. Send the same request without `dry_run` to resolve these #{matched}.",
        else: "Resolved issues reopen automatically if a new event arrives."
      ),
      remaining > 0 &&
        "#{remaining} more matching issues are over the limit of #{@bulk_resolve_limit} per call; " <>
          "call again to continue.",
      skipped_ids not in [nil, []] &&
        "Skipped ids are not in this project, not unresolved, or don't match `last_seen_before`."
    ]
    |> Enum.filter(& &1)
    |> Enum.join("\n")
  end

  defp bulk_sample_table(project, issues) do
    rows =
      issues
      |> Enum.take(@bulk_resolve_sample)
      |> Enum.map(fn issue ->
        "| #{issue.id} | #{cell(issue.title)} | #{IssueText.format_datetime(issue.last_seen_at)} | " <>
          "#{url(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}")} |"
      end)

    more = length(issues) - @bulk_resolve_sample

    Enum.join(
      ["| ID | Title | Last seen | Details |", "|---|---|---|---|" | rows] ++
        if(more > 0, do: ["", "… and #{more} more."], else: []),
      "\n"
    )
  end

  defp fetch_project(conn, slug) do
    case Projects.get_project_for_user_by_slug(conn.assigns.current_scope.user, slug) do
      nil -> {:error, not_found(conn, "Project not found.")}
      project -> {:ok, project}
    end
  end

  defp fetch_issue(project, id) do
    with {:ok, id} <- parse_id(id),
         %{} = issue <- Projects.get_error_event(project, id) do
      {:ok, issue}
    else
      _ -> :issue_not_found
    end
  end

  defp full_issue_text(project, issue, frame_mode) do
    occurrence =
      case Projects.list_occurrences(issue, 1, 1) do
        {[occurrence | _], _total} -> occurrence
        _ -> nil
      end

    IssueText.issue_copy_text(project, issue, occurrence, frame_mode)
  end

  defp issue_table(project, issues) do
    rows =
      Enum.map(issues, fn issue ->
        "| #{issue.id} | #{cell(issue.title)} | #{issue.level} | #{issue.status} | " <>
          "#{issue.occurrence_count} | #{IssueText.format_datetime(issue.last_seen_at)} | " <>
          "#{cell(issue.culprit || "-")} | #{url(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}")} |"
      end)

    Enum.join(
      [
        "| ID | Title | Level | Status | Events | Last seen | Culprit | Details |",
        "|---|---|---|---|---|---|---|---|" | rows
      ],
      "\n"
    )
  end

  defp occurrence_table(project, issue, occurrences) do
    rows =
      Enum.map(occurrences, fn occurrence ->
        "| #{occurrence.id} | #{IssueText.format_datetime(occurrence.timestamp)} | " <>
          "#{cell(occurrence.event_id)} | #{cell(occurrence.request_url || "-")} | " <>
          "#{cell(IssueText.primary_exception_title(occurrence) || "-")} | " <>
          "#{url(~p"/api/v1/projects/#{project.slug}/issues/#{issue.id}/occurrences/#{occurrence.id}")} |"
      end)

    Enum.join(
      [
        "| ID | Timestamp | Event ID | Request URL | Exception | Details |",
        "|---|---|---|---|---|---|" | rows
      ],
      "\n"
    )
  end

  defp pagination(path, params, page, total_pages, total_count, noun) do
    query = Map.drop(params, ["slug", "id", "page"])

    links =
      [
        page > 1 && "Previous: #{page_url(path, query, page - 1)}",
        page < total_pages && "Next: #{page_url(path, query, page + 1)}"
      ]
      |> Enum.filter(& &1)

    Enum.join(["Page #{page} of #{total_pages} (#{total_count} #{noun})" | links], "\n")
  end

  defp page_url(path, query, page) do
    base = String.trim_trailing(url(~p"/"), "/")
    "#{base}#{path}?#{URI.encode_query(Map.put(query, "page", page))}"
  end

  defp markdown(conn, parts) when is_list(parts), do: markdown(conn, Enum.join(parts, "\n\n"))

  defp markdown(conn, body) do
    conn
    |> put_resp_content_type("text/markdown")
    |> send_resp(200, String.trim_trailing(body) <> "\n")
  end

  defp not_found(conn, message) do
    conn
    |> put_resp_content_type("text/markdown")
    |> send_resp(:not_found, "# Not found\n\n#{message}\n")
  end

  defp unprocessable(conn, message) do
    conn
    |> put_resp_content_type("text/markdown")
    |> send_resp(:unprocessable_entity, "# Not updated\n\n#{message}\n")
  end

  defp bad_request(conn, message) do
    conn
    |> put_resp_content_type("text/markdown")
    |> send_resp(:bad_request, "# Bad request\n\n#{message}\n")
  end

  # Keeps table rows intact when values contain pipes or newlines.
  defp cell(value) do
    value
    |> to_string()
    |> String.replace("|", "\\|")
    |> String.replace(~r/\s*\n\s*/, " ")
  end

  defp full?(params), do: Map.get(params, "full") in ["true", "1"]

  defp frame_mode(%{"frames" => "all"}), do: "all"
  defp frame_mode(_params), do: "in_app"

  defp page(params), do: positive_int(Map.get(params, "page"), 1)

  defp per_page(params, limits, full?) do
    {default, max} =
      if full?, do: {limits.full_default, limits.full_max}, else: {limits.default, limits.max}

    params |> Map.get("per_page") |> positive_int(default) |> min(max)
  end

  defp positive_int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} when int > 0 -> int
      _ -> default
    end
  end

  defp positive_int(_value, default), do: default

  defp parse_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {int, ""} when int > 0 -> {:ok, int}
      _ -> :error
    end
  end

  defp parse_id(_id), do: :error
end
