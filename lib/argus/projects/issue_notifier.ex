defmodule Argus.Projects.IssueNotifier do
  @moduledoc """
  Email and webhook delivery for issue lifecycle events.

  Delivery runs outside the ingest transaction. If email or webhook delivery fails, Argus still
  stores the issue and returns success to the SDK.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Argus.Accounts.User
  alias Argus.Mailer
  alias Argus.Projects.{ErrorEvent, ErrorOccurrence, Project, WebhookTemplate}
  alias Argus.Repo

  @task_supervisor Argus.TaskSupervisor
  @issue_events [:created, :reopened, :assigned, :unassigned, :resolved, :ignored, :unresolved]
  @status_events [:resolved, :ignored, :unresolved]
  @webhook_events @issue_events

  def send_test_webhook(%Project{} = project) do
    case project_webhook(project) do
      nil ->
        {:error, :not_configured}

      {webhook_url, template} ->
        project
        |> test_webhook_payload()
        |> render_and_post_webhook(webhook_url, template, "issue webhook test")
    end
  end

  def notify_async(%ErrorEvent{} = issue, event, opts \\ [])
      when event in @issue_events do
    cond do
      Keyword.get(opts, :sync?, false) ->
        opts = Keyword.delete(opts, :sync?)
        deliver(issue, event, opts)

      sync_delivery?() ->
        @task_supervisor
        |> Task.Supervisor.async_nolink(fn -> deliver_from_task(issue, event, opts) end)
        |> Task.await(:infinity)

      true ->
        Task.Supervisor.start_child(@task_supervisor, fn ->
          deliver_from_task(issue, event, opts)
        end)

        :ok
    end
  rescue
    error ->
      Logger.warning("failed to start issue notification task: #{Exception.message(error)}")
      :ok
  end

  def notify_webhook_async(%ErrorEvent{} = issue, event, opts \\ [])
      when event in @webhook_events and is_list(opts) do
    Task.Supervisor.start_child(@task_supervisor, fn ->
      deliver_webhook_event(issue, event, opts)
    end)

    :ok
  rescue
    error ->
      Logger.warning("failed to start issue webhook task: #{Exception.message(error)}")
      :ok
  end

  @bulk_email_sample 20
  @bulk_title_sample 3

  @doc """
  One summary for issues resolved together by date (`Projects.resolve_matching_issues/3`), sent
  through the same channels as a resolve notification: the project webhook (event
  `issues_bulk_resolved`, with the usual payload keys plus `bulk`) and one email to each person a
  resolve notification for any of the issues would reach.

  Options: `:actor`, `:last_seen_before`, `:remaining` (matching issues left over the per-call
  limit), `:sync?`.
  """
  def notify_bulk_resolved_async(%Project{} = project, issues, opts \\ [])
      when is_list(issues) and is_list(opts) do
    cond do
      Keyword.get(opts, :sync?, false) ->
        deliver_bulk_resolved(project, issues, Keyword.delete(opts, :sync?))

      sync_delivery?() ->
        @task_supervisor
        |> Task.Supervisor.async_nolink(fn -> bulk_resolved_from_task(project, issues, opts) end)
        |> Task.await(:infinity)

      true ->
        Task.Supervisor.start_child(@task_supervisor, fn ->
          bulk_resolved_from_task(project, issues, opts)
        end)

        :ok
    end
  rescue
    error ->
      Logger.warning(
        "failed to start bulk resolve notification task: #{Exception.message(error)}"
      )

      :ok
  end

  def deliver_bulk_resolved(%Project{} = project, issues, opts \\ []) do
    project = Repo.preload(project, [team: [team_members: :user]], force: true)
    issues = Repo.preload(issues, :assignee)
    summary = bulk_summary(project, issues, opts)

    if Mailer.enabled?() do
      issues
      |> Enum.flat_map(fn issue -> recipients(%{issue | project: project}, :resolved) end)
      |> Enum.uniq_by(& &1.id)
      |> Enum.each(fn recipient ->
        summary |> bulk_resolved_email(recipient) |> Mailer.try_deliver()
      end)
    end

    case project_webhook(project) do
      nil ->
        :ok

      {webhook_url, template} ->
        summary
        |> bulk_resolved_payload()
        |> render_and_post_webhook(webhook_url, template, "bulk resolve webhook")

        :ok
    end
  end

  defp bulk_resolved_from_task(project, issues, opts) do
    unless project_webhook(project) &&
             match?({Req.Test, _stub}, Keyword.get(req_options(), :plug)) do
      Process.delete(:"$callers")
    end

    deliver_bulk_resolved(project, issues, opts)
  end

  defp bulk_summary(project, issues, opts) do
    actor = Keyword.get(opts, :actor)
    remaining = Keyword.get(opts, :remaining, 0)
    count = length(issues)
    since = format_since(Keyword.get(opts, :last_seen_before))
    noun = if count == 1, do: "issue", else: "issues"
    by = if actor, do: " (by #{user_name(actor)})", else: ""

    sample =
      Enum.map(issues, fn issue ->
        %{
          id: issue.id,
          title: issue.title,
          last_seen_at: DateTime.to_iso8601(issue.last_seen_at),
          url: issue_url(%{issue | project: project})
        }
      end)

    titles = sample |> Enum.take(@bulk_title_sample) |> Enum.map_join(", ", & &1.title)
    more = count - @bulk_title_sample

    title =
      "Resolved #{count} #{noun} not seen since #{since}#{by}: #{titles}" <>
        if(more > 0, do: ", and #{more} more", else: "") <>
        if(remaining > 0, do: ". #{remaining} more matching issues remain unresolved", else: "")

    %{
      project: project,
      actor: actor,
      count: count,
      remaining: remaining,
      since: since,
      headline: "Resolved #{count} #{noun} not seen since #{since}#{by}",
      title: title,
      sample: sample,
      occurrence_count: Enum.sum(Enum.map(issues, & &1.occurrence_count)),
      url: "#{ArgusWeb.Endpoint.url()}/projects/#{project.slug}/issues?status=resolved"
    }
  end

  defp format_since(%DateTime{hour: 0, minute: 0, second: 0} = datetime),
    do: datetime |> DateTime.to_date() |> Date.to_iso8601()

  defp format_since(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp format_since(_other), do: "the given date"

  defp bulk_summary_lines(summary) do
    sample = Enum.take(summary.sample, @bulk_email_sample)
    more = summary.count - length(sample)

    Enum.map(sample, &"- ##{&1.id} #{&1.title} (last seen #{&1.last_seen_at})") ++
      if(more > 0, do: ["… and #{more} more."], else: []) ++
      if(summary.remaining > 0,
        do: [
          "#{summary.remaining} more matching issues are still unresolved (over the per-call limit)."
        ],
        else: []
      )
  end

  defp bulk_resolved_payload(summary) do
    project = summary.project
    change = %{field: :status, from: :unresolved, to: :resolved}

    %{
      event: "issues_bulk_resolved",
      event_label: summary.headline,
      occurred_at: DateTime.utc_now(:second) |> DateTime.to_iso8601(),
      issue: %{
        id: nil,
        title: summary.title,
        message: Enum.join([summary.headline <> "." | bulk_summary_lines(summary)], "\n"),
        reason: nil,
        code_path: nil,
        request_path: nil,
        fingerprint: nil,
        level: nil,
        status: :resolved,
        occurrence_count: summary.occurrence_count,
        culprit: nil,
        platform: nil
      },
      project: %{id: project.id, name: project.name, slug: project.slug},
      team: %{id: project.team.id, name: project.team.name},
      actor: webhook_user(summary.actor),
      target_user: nil,
      assignee: nil,
      change: change,
      status_change: %{from: :unresolved, to: :resolved},
      assignment_change: nil,
      occurrence: nil,
      request: nil,
      sdk: nil,
      tags: nil,
      contexts: nil,
      extra: nil,
      bulk: %{
        count: summary.count,
        remaining: summary.remaining,
        last_seen_before: summary.since,
        sample: Enum.take(summary.sample, @bulk_email_sample)
      },
      url: summary.url
    }
  end

  defp bulk_resolved_email(summary, %User{} = recipient) do
    project = summary.project
    lines = bulk_summary_lines(summary)
    actor_line = actor_text_line(summary.actor)

    text_body = """
    #{recipient.name},

    #{summary.headline} in #{project.name} (#{project.team.name}).
    They reopen automatically if they happen again.
    #{actor_line}
    #{Enum.join(lines, "\n")}

    Resolved issues:
    #{summary.url}
    """

    html_lines =
      Enum.map_join(lines, "\n", fn line ->
        ~s(<li style="margin: 0 0 4px 0;">#{escape(line)}</li>)
      end)

    html_body = """
    <div style="font-family: ui-sans-serif, system-ui, sans-serif; color: #111827; line-height: 1.6; max-width: 560px; margin: 0 auto; padding: 24px;">
      <p style="margin: 0 0 12px 0;">#{escape(recipient.name)},</p>
      <p style="margin: 0 0 16px 0;"><strong>#{escape(summary.headline)}</strong> in <strong>#{escape(project.name)}</strong> (#{escape(project.team.name)}). They reopen automatically if they happen again.</p>
      <ul style="margin: 0 0 20px 0; padding: 16px 16px 16px 32px; border: 1px solid #e5e7eb; background: #ffffff; color: #4b5563;">
        #{html_lines}
      </ul>
      <p style="margin: 0;">
        <a href="#{summary.url}" style="display: inline-block; background: #0ea5e9; color: #ffffff; text-decoration: none; padding: 10px 16px; font-weight: 600;">Open resolved issues</a>
      </p>
    </div>
    """

    noun = if summary.count == 1, do: "issue", else: "issues"

    Swoosh.Email.new()
    |> Swoosh.Email.to({recipient.name, recipient.email})
    |> Swoosh.Email.from(Mailer.from())
    |> Swoosh.Email.subject(
      "[Argus] Issues resolved in #{project.name}: #{summary.count} #{noun} not seen since #{summary.since}"
    )
    |> Swoosh.Email.text_body(text_body)
    |> Swoosh.Email.html_body(html_body)
  end

  defp escape(value),
    do: value |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  def deliver(%ErrorEvent{} = issue, event, opts \\ []) when event in @issue_events do
    issue
    |> deliver_emails(event, opts)
    |> deliver_webhook(event, opts)

    :ok
  end

  def deliver_webhook_event(%ErrorEvent{} = issue, event, opts \\ [])
      when event in @webhook_events and is_list(opts) do
    issue
    |> Repo.preload(assignee: [], project: :team)
    |> deliver_webhook(event, opts)

    :ok
  end

  defp deliver_from_task(%ErrorEvent{} = issue, event, opts) do
    unless req_test_webhook?(issue) do
      Process.delete(:"$callers")
    end

    deliver(issue, event, opts)
  end

  defp req_test_webhook?(%ErrorEvent{} = issue) do
    project_webhook(issue.project) && match?({Req.Test, _stub}, Keyword.get(req_options(), :plug))
  end

  # Failures are logged by `Mailer.try_deliver/1` and never stop the webhook that follows.
  defp deliver_emails(%ErrorEvent{} = issue, event, opts) do
    if Mailer.enabled?() do
      Enum.each(recipients(issue, event), fn recipient ->
        issue |> issue_email(recipient, event, opts) |> Mailer.try_deliver()
      end)
    end

    issue
  end

  defp deliver_webhook(%ErrorEvent{} = issue, event, opts) do
    case project_webhook(issue.project) do
      nil ->
        :ok

      {webhook_url, template} ->
        issue
        |> webhook_payload(event, opts)
        |> render_and_post_webhook(webhook_url, template, "issue webhook")
        |> case do
          :ok -> :ok
          {:error, _reason} -> :ok
        end
    end
  end

  defp recipients(%ErrorEvent{} = issue, :assigned) do
    case issue.assignee do
      %User{} = assignee when not is_nil(assignee.confirmed_at) -> [assignee]
      _ -> []
    end
  end

  defp recipients(%ErrorEvent{} = issue, :unassigned), do: team_recipients(issue)

  defp recipients(%ErrorEvent{} = issue, event)
       when event in [:created, :reopened] or event in @status_events do
    case issue.assignee do
      %User{} = assignee when not is_nil(assignee.confirmed_at) -> [assignee]
      _ -> team_recipients(issue)
    end
  end

  defp team_recipients(%ErrorEvent{} = issue), do: team_recipients(issue.project)

  defp team_recipients(%Project{} = project) do
    project.team.team_members
    |> Enum.map(& &1.user)
    |> Enum.filter(&confirmed_user?/1)
    |> Enum.uniq_by(& &1.id)
  end

  defp confirmed_user?(%User{confirmed_at: %DateTime{}}), do: true
  defp confirmed_user?(_user), do: false

  defp issue_email(%ErrorEvent{} = issue, %User{} = recipient, event, opts) do
    project = issue.project
    action = event_label(event)
    url = issue_url(issue)
    actor = Keyword.get(opts, :actor)
    change = Keyword.get(opts, :change)
    actor_line = actor_text_line(actor)
    change_line = change_text_line(change)
    actor_html = actor_html_line(actor)
    change_html = change_html_line(change)

    text_body = """
    #{recipient.name},

    #{action} in #{project.name} (#{project.team.name}).

    Title: #{issue.title}
    Level: #{issue.level}
    Status: #{issue.status}
    Culprit: #{issue.culprit || "No culprit captured"}
    Occurrences: #{issue.occurrence_count}
    #{actor_line}#{change_line}

    Open issue:
    #{url}
    """

    html_body = """
    <div style="font-family: ui-sans-serif, system-ui, sans-serif; color: #111827; line-height: 1.6; max-width: 560px; margin: 0 auto; padding: 24px;">
      <p style="margin: 0 0 12px 0;">#{recipient.name},</p>
      <p style="margin: 0 0 16px 0;"><strong>#{action}</strong> in <strong>#{project.name}</strong> (#{project.team.name}).</p>
      <div style="margin: 0 0 20px 0; padding: 16px; border: 1px solid #e5e7eb; background: #ffffff;">
        <p style="margin: 0 0 8px 0;"><strong>#{issue.title}</strong></p>
        <p style="margin: 0 0 4px 0; color: #4b5563;">Level: #{issue.level}</p>
        <p style="margin: 0 0 4px 0; color: #4b5563;">Status: #{issue.status}</p>
        <p style="margin: 0 0 4px 0; color: #4b5563;">Culprit: #{issue.culprit || "No culprit captured"}</p>
        <p style="margin: 0; color: #4b5563;">Occurrences: #{issue.occurrence_count}</p>
        #{actor_html}
        #{change_html}
      </div>
      <p style="margin: 0;">
        <a href="#{url}" style="display: inline-block; background: #0ea5e9; color: #ffffff; text-decoration: none; padding: 10px 16px; font-weight: 600;">Open issue</a>
      </p>
    </div>
    """

    Swoosh.Email.new()
    |> Swoosh.Email.to({recipient.name, recipient.email})
    |> Swoosh.Email.from(Mailer.from())
    |> Swoosh.Email.subject("[Argus] #{subject_prefix(event)} in #{project.name}: #{issue.title}")
    |> Swoosh.Email.text_body(text_body)
    |> Swoosh.Email.html_body(html_body)
  end

  defp webhook_payload(%ErrorEvent{} = issue, event, opts) do
    occurrence = latest_occurrence(issue)
    actor = Keyword.get(opts, :actor)
    target_user = Keyword.get(opts, :target_user)
    status_change = Keyword.get(opts, :status_change)
    assignment_change = Keyword.get(opts, :assignment_change)

    %{
      event: webhook_event(event),
      event_label: webhook_event_label(event, issue, opts),
      occurred_at: DateTime.to_iso8601(issue.last_seen_at),
      issue: issue_payload(issue, occurrence),
      project: %{
        id: issue.project.id,
        name: issue.project.name,
        slug: issue.project.slug
      },
      team: %{
        id: issue.project.team.id,
        name: issue.project.team.name
      },
      actor: webhook_user(actor),
      target_user: webhook_user(target_user),
      assignee: webhook_user(issue.assignee),
      change: webhook_change(Keyword.get(opts, :change)),
      status_change: status_change_payload(status_change),
      assignment_change: assignment_change_payload(assignment_change),
      occurrence: occurrence_payload(issue, occurrence),
      request: request_payload(issue, occurrence),
      sdk: sdk_payload(issue, occurrence),
      tags: tags_payload(issue, occurrence),
      contexts: contexts_payload(issue, occurrence),
      extra: extra_payload(issue, occurrence),
      url: issue_url(issue)
    }
  end

  defp webhook_user(nil), do: nil

  defp webhook_user(%User{} = user) do
    %{
      id: user.id,
      name: user.name,
      email: user.email
    }
  end

  defp status_change_payload(nil), do: nil

  defp status_change_payload(%{from: from, to: to}) do
    %{
      from: from,
      to: to
    }
  end

  defp assignment_change_payload(nil), do: nil

  defp assignment_change_payload(%{from: from, to: to}) do
    %{
      from: webhook_user(from),
      to: webhook_user(to)
    }
  end

  defp webhook_change(nil), do: nil

  defp webhook_change(%{} = change), do: change

  defp issue_url(%ErrorEvent{} = issue) do
    "#{ArgusWeb.Endpoint.url()}/projects/#{issue.project.slug}/issues/#{issue.id}"
  end

  defp event_label(:created), do: "A new issue was detected"
  defp event_label(:reopened), do: "A resolved issue reappeared"
  defp event_label(:assigned), do: "An issue was assigned"
  defp event_label(:unassigned), do: "An issue was unassigned"
  defp event_label(:resolved), do: "An issue was resolved"
  defp event_label(:ignored), do: "An issue was ignored"
  defp event_label(:unresolved), do: "An issue was marked unresolved"

  defp webhook_event_label(:created, %ErrorEvent{} = issue, _opts) do
    case issue.assignee do
      %User{} = assignee -> "A new issue assigned to #{assignee.name} was detected"
      _ -> event_label(:created)
    end
  end

  defp webhook_event_label(:reopened, %ErrorEvent{} = issue, opts) do
    case Keyword.get(opts, :actor) do
      %User{} = actor ->
        "#{actor.name} reopened this issue"

      _ ->
        case issue.assignee do
          %User{} = assignee -> "A resolved issue assigned to #{assignee.name} reappeared"
          _ -> event_label(:reopened)
        end
    end
  end

  defp webhook_event_label(:assigned, _issue, opts) do
    case Keyword.get(opts, :target_user) do
      %User{} = target_user ->
        "#{user_name(Keyword.get(opts, :actor))} assigned this issue to #{target_user.name}"

      _ ->
        event_label(:assigned)
    end
  end

  defp webhook_event_label(:unassigned, _issue, opts) do
    case Keyword.get(opts, :target_user) do
      %User{} = target_user ->
        "#{user_name(Keyword.get(opts, :actor))} unassigned #{target_user.name} from this issue"

      _ ->
        event_label(:unassigned)
    end
  end

  defp webhook_event_label(:unresolved, _issue, _opts), do: event_label(:unresolved)

  defp webhook_event_label(:resolved, _issue, opts) do
    case Keyword.get(opts, :actor) do
      %User{} = actor -> "#{actor.name} marked this issue as resolved"
      _ -> event_label(:resolved)
    end
  end

  defp webhook_event_label(:ignored, _issue, opts) do
    case Keyword.get(opts, :actor) do
      %User{} = actor -> "#{actor.name} marked this issue as ignored"
      _ -> event_label(:ignored)
    end
  end

  defp user_name(%User{name: name}) when is_binary(name) and name != "", do: name
  defp user_name(_user), do: "Someone"

  defp subject_prefix(:created), do: "New issue"
  defp subject_prefix(:reopened), do: "Issue reappeared"
  defp subject_prefix(:assigned), do: "Issue assigned"
  defp subject_prefix(:unassigned), do: "Issue unassigned"
  defp subject_prefix(:resolved), do: "Issue resolved"
  defp subject_prefix(:ignored), do: "Issue ignored"
  defp subject_prefix(:unresolved), do: "Issue unresolved"

  defp webhook_event(:created), do: "issue_created"
  defp webhook_event(:reopened), do: "issue_reopened"
  defp webhook_event(:assigned), do: "issue_assigned"
  defp webhook_event(:unassigned), do: "issue_unassigned"
  defp webhook_event(:resolved), do: "issue_resolved"
  defp webhook_event(:ignored), do: "issue_ignored"
  defp webhook_event(:unresolved), do: "issue_unresolved"

  defp actor_text_line(nil), do: ""

  defp actor_text_line(%User{} = actor) do
    "Changed by: #{actor.name} <#{actor.email}>\n"
  end

  defp change_text_line(nil), do: ""

  defp change_text_line(%{field: field, from: from, to: to}) do
    "Change: #{field} from #{format_change_value(from)} to #{format_change_value(to)}\n"
  end

  defp actor_html_line(nil), do: ""

  defp actor_html_line(%User{} = actor) do
    ~s(<p style="margin: 8px 0 0 0; color: #4b5563;">Changed by: #{actor.name} &lt;#{actor.email}&gt;</p>)
  end

  defp change_html_line(nil), do: ""

  defp change_html_line(%{field: field, from: from, to: to}) do
    ~s(<p style="margin: 4px 0 0 0; color: #4b5563;">Change: #{field} from #{format_change_value(from)} to #{format_change_value(to)}</p>)
  end

  defp format_change_value(nil), do: "none"
  defp format_change_value(value) when is_atom(value), do: Atom.to_string(value)
  defp format_change_value(value), do: to_string(value)

  defp test_webhook_payload(%Project{} = project) do
    project = Repo.preload(project, :team)
    timestamp = DateTime.utc_now() |> DateTime.truncate(:second)
    request_url = "#{ArgusWeb.Endpoint.url()}/projects/#{project.slug}/settings"
    request_path = "/projects/#{project.slug}/settings"
    message = "This is a test webhook from Argus."
    reason = "Test exception for webhook delivery"
    code_path = "ArgusWeb.ProjectLive.Settings.handle_event/3"

    %{
      event: "webhook_test",
      event_label: "Test issue webhook",
      occurred_at: DateTime.to_iso8601(timestamp),
      issue: %{
        id: 0,
        title: "RuntimeError: #{reason}",
        message: message,
        reason: reason,
        code_path: code_path,
        request_path: request_path,
        fingerprint: "webhook_test|RuntimeError|#{code_path}",
        level: :error,
        status: :unresolved,
        occurrence_count: 1,
        culprit: code_path,
        platform: "elixir"
      },
      project: %{
        id: project.id,
        name: project.name,
        slug: project.slug
      },
      team: %{
        id: project.team.id,
        name: project.team.name
      },
      actor: nil,
      target_user: nil,
      assignee: nil,
      change: nil,
      status_change: nil,
      assignment_change: nil,
      occurrence: %{
        event_id: "webhook-test",
        timestamp: DateTime.to_iso8601(timestamp),
        request_url: request_url,
        request_path: request_path,
        message: message,
        reason: reason,
        code_path: code_path,
        exception: %{
          type: "RuntimeError",
          value: reason,
          handled: false
        }
      },
      request: %{
        url: request_url,
        path: request_path,
        method: "POST"
      },
      sdk: %{
        "name" => "argus",
        "version" => to_string(Application.spec(:argus, :vsn))
      },
      tags: %{
        "environment" => "test",
        "source" => "admin"
      },
      contexts: %{
        "runtime" => %{"name" => "BEAM"}
      },
      extra: %{
        "note" => "This payload is generated from the admin test button."
      },
      url: request_url
    }
  end

  defp project_webhook(%Project{} = project) do
    with webhook_url when is_binary(webhook_url) <- present_string(project.webhook_url),
         template when is_binary(template) <- present_string(project.webhook_body_template) do
      {webhook_url, template}
    else
      _ -> nil
    end
  end

  defp render_and_post_webhook(payload, webhook_url, template, label) do
    with {:ok, body} <- WebhookTemplate.render(template, payload),
         :ok <- post_webhook(webhook_url, body) do
      :ok
    else
      {:error, {:unexpected_status, status, body}} ->
        Logger.warning("#{label} returned unexpected status #{status}: #{inspect(body)}")
        {:error, {:unexpected_status, status}}

      {:error, reason} ->
        Logger.warning("failed to deliver #{label}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp post_webhook(webhook_url, payload) do
    case Req.post(
           Keyword.merge(req_options(),
             url: webhook_url,
             json: payload
           )
         ) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:unexpected_status, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp req_options do
    Application.get_env(:argus, __MODULE__, [])
    |> Keyword.get(:req_options, [])
  end

  defp sync_delivery? do
    Application.get_env(:argus, __MODULE__, [])
    |> Keyword.get(:sync?, false)
  end

  defp latest_occurrence(%ErrorEvent{id: issue_id}) do
    Repo.one(
      from(occurrence in ErrorOccurrence,
        where: occurrence.error_event_id == ^issue_id,
        order_by: [desc: occurrence.timestamp, desc: occurrence.id],
        limit: 1
      )
    )
  end

  defp issue_payload(%ErrorEvent{} = issue, occurrence) do
    %{
      id: issue.id,
      title: issue.title,
      message: occurrence_message(issue, occurrence),
      reason: occurrence_reason(issue, occurrence),
      code_path: occurrence_code_path(issue, occurrence),
      request_path: request_path(issue, occurrence),
      fingerprint: issue.fingerprint,
      level: issue.level,
      status: issue.status,
      occurrence_count: issue.occurrence_count,
      culprit: issue.culprit,
      platform: issue.platform
    }
  end

  defp occurrence_payload(%ErrorEvent{} = issue, %ErrorOccurrence{} = occurrence) do
    %{
      event_id: occurrence.event_id,
      timestamp: DateTime.to_iso8601(occurrence.timestamp),
      request_url: request_url(issue, occurrence),
      request_path: request_path(issue, occurrence),
      message: occurrence_message(issue, occurrence),
      reason: occurrence_reason(issue, occurrence),
      code_path: occurrence_code_path(issue, occurrence),
      exception: exception_payload(occurrence)
    }
  end

  defp occurrence_payload(%ErrorEvent{} = issue, nil) do
    %{
      event_id: nil,
      timestamp: nil,
      request_url: request_url(issue, nil),
      request_path: request_path(issue, nil),
      message: occurrence_message(issue, nil),
      reason: occurrence_reason(issue, nil),
      code_path: occurrence_code_path(issue, nil),
      exception: nil
    }
  end

  defp request_payload(issue, occurrence) do
    request = request_details(issue, occurrence)

    %{
      url: request["url"],
      path: request["path"],
      method: request["method"]
    }
  end

  defp sdk_payload(issue, occurrence) do
    occurrence
    |> raw_payload_value("sdk")
    |> fallback_map(issue.sdk)
  end

  defp tags_payload(issue, occurrence) do
    occurrence
    |> raw_payload_value("tags")
    |> fallback_map(issue.tags)
  end

  defp contexts_payload(issue, occurrence) do
    occurrence
    |> raw_payload_value("contexts")
    |> fallback_map(issue.contexts)
  end

  defp extra_payload(issue, occurrence) do
    occurrence
    |> raw_payload_value("extra")
    |> fallback_map(issue.extra)
  end

  defp occurrence_message(%ErrorEvent{} = issue, %ErrorOccurrence{} = occurrence) do
    occurrence
    |> raw_payload()
    |> case do
      %{"message" => message} when is_binary(message) and message != "" ->
        message

      %{"logentry" => %{"formatted" => message}} when is_binary(message) and message != "" ->
        message

      _ ->
        primary_exception_title(occurrence) || issue.title
    end
  end

  defp occurrence_message(%ErrorEvent{} = issue, nil), do: issue.title

  defp occurrence_reason(%ErrorEvent{} = issue, %ErrorOccurrence{} = occurrence) do
    occurrence
    |> primary_exception()
    |> case do
      %{} = exception -> exception["value"] || occurrence_message(issue, occurrence)
      _ -> occurrence_message(issue, occurrence)
    end
  end

  defp occurrence_reason(%ErrorEvent{} = issue, nil), do: issue.title

  defp occurrence_code_path(%ErrorEvent{} = issue, %ErrorOccurrence{} = occurrence) do
    occurrence
    |> primary_exception()
    |> best_frame()
    |> frame_code_path()
    |> case do
      nil -> issue.culprit
      code_path -> code_path
    end
  end

  defp occurrence_code_path(%ErrorEvent{} = issue, nil), do: issue.culprit

  defp request_url(issue, occurrence) do
    request_details(issue, occurrence)["url"]
  end

  defp request_path(issue, occurrence) do
    request_details(issue, occurrence)["path"]
  end

  defp request_details(%ErrorEvent{} = issue, occurrence) do
    request =
      occurrence
      |> raw_payload_value("request")
      |> fallback_map(issue.request)

    url =
      occurrence
      |> case do
        %ErrorOccurrence{request_url: request_url} -> request_url
        _ -> nil
      end
      |> present_string()
      |> case do
        nil -> request["url"]
        request_url -> request_url
      end

    %{
      "url" => url,
      "path" => request_path_from_url(url),
      "method" => request["method"]
    }
  end

  defp exception_payload(%ErrorOccurrence{} = occurrence) do
    case primary_exception(occurrence) do
      %{} = exception ->
        %{
          type: exception["type"],
          value: exception["value"],
          handled: handled_exception?(occurrence)
        }

      _ ->
        nil
    end
  end

  defp primary_exception(%ErrorOccurrence{} = occurrence) do
    case occurrence.exception_values do
      [%{} = exception | _] -> exception
      _ -> nil
    end
  end

  defp primary_exception_title(%ErrorOccurrence{} = occurrence) do
    case primary_exception(occurrence) do
      %{} = exception ->
        [exception["type"], exception["value"]]
        |> Enum.reject(&blank?/1)
        |> Enum.join(": ")
        |> present_string()

      _ ->
        nil
    end
  end

  defp handled_exception?(%ErrorOccurrence{} = occurrence) do
    occurrence
    |> primary_exception()
    |> get_in(["mechanism", "handled"])
    |> case do
      nil -> false
      value -> value
    end
  end

  defp best_frame(%{} = exception) do
    frames =
      exception
      |> get_in(["stacktrace", "frames"])
      |> case do
        frames when is_list(frames) -> Enum.reverse(frames)
        _ -> []
      end

    Enum.find(frames, & &1["in_app"]) || List.first(frames)
  end

  defp best_frame(_exception), do: nil

  defp frame_code_path(nil), do: nil

  defp frame_code_path(frame) when is_map(frame) do
    base =
      cond do
        present_string(frame["module"]) && present_string(frame["function"]) ->
          "#{frame["module"]}.#{frame["function"]}"

        present_string(frame["filename"]) && present_string(frame["function"]) ->
          "#{frame["filename"]}:#{frame["function"]}"

        present_string(frame["module"]) ->
          frame["module"]

        present_string(frame["filename"]) ->
          frame["filename"]

        present_string(frame["function"]) ->
          frame["function"]

        true ->
          nil
      end

    case {base, frame["lineno"]} do
      {nil, _} -> nil
      {base, line} when is_integer(line) -> "#{base}:#{line}"
      {base, _} -> base
    end
  end

  defp frame_code_path(_frame), do: nil

  defp request_path_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{path: path, query: query} when is_binary(path) and path != "" and is_binary(query) ->
        path <> "?" <> query

      %URI{path: path} when is_binary(path) and path != "" ->
        path

      _ ->
        nil
    end
  end

  defp request_path_from_url(_url), do: nil

  defp raw_payload_value(%ErrorOccurrence{} = occurrence, key) when is_binary(key) do
    occurrence
    |> raw_payload()
    |> Map.get(key)
    |> normalize_map()
  end

  defp raw_payload_value(_occurrence, _key), do: %{}

  defp raw_payload(%ErrorOccurrence{raw_payload: payload}) when is_map(payload), do: payload
  defp raw_payload(_occurrence), do: %{}

  defp fallback_map(value, fallback) do
    value = normalize_map(value)
    if value == %{}, do: normalize_map(fallback), else: value
  end

  defp normalize_map(value) when is_map(value) do
    Map.new(value, fn {key, val} -> {to_string(key), val} end)
  end

  defp normalize_map(_value), do: %{}

  defp blank?(value), do: value in [nil, "", []]

  defp present_string(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present_string(_value), do: nil
end
