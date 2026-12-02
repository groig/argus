defmodule ArgusWeb.IssuesLive.Index do
  use ArgusWeb, :live_view

  alias Argus.Projects
  alias Argus.Teams
  alias ArgusWeb.AppShell

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} sidebar={@sidebar}>
      <.header>
        {@project.name}
        <:subtitle>Grouped issues for {@project.team.name}. New events stream in live.</:subtitle>
        <:actions>
          <.button navigate={~p"/projects/#{@project.slug}/logs"} variant="secondary">Logs</.button>
          <.button navigate={~p"/projects/#{@project.slug}/metrics"} variant="secondary">
            Metrics
          </.button>
          <.button
            :if={@can_manage_project?}
            navigate={~p"/projects/#{@project.slug}/settings"}
            variant="ghost"
          >
            Settings
          </.button>
        </:actions>
      </.header>

      <section
        id="issues-page-shortcuts"
        phx-hook="KeyboardShortcuts"
        class={[
          "overflow-hidden border border-t-4 border-zinc-200 bg-white shadow-[0_1px_3px_rgba(15,23,42,0.08)]",
          project_accent_border_class(@project)
        ]}
      >
        <div class="border-b border-zinc-200 bg-slate-50 px-4 py-4 sm:px-6 sm:py-5">
          <div class="flex flex-col gap-4 lg:flex-row lg:items-end lg:justify-between">
            <.form
              for={@filter_form}
              id="issue-filters"
              phx-change="filter"
              class="grid gap-4 sm:grid-cols-3 lg:w-3/4"
            >
              <.input
                field={@filter_form[:search]}
                type="search"
                label="Search title"
                placeholder="Search issues"
              />
              <.input
                field={@filter_form[:level]}
                type="select"
                label="Level"
                options={[
                  {"All levels", "all"},
                  {"Error", "error"},
                  {"Warning", "warning"},
                  {"Info", "info"}
                ]}
              />
              <.input
                field={@filter_form[:status]}
                type="select"
                label="Status"
                options={[
                  {"All statuses", "all"},
                  {"Unresolved", "unresolved"},
                  {"Resolved", "resolved"},
                  {"Ignored", "ignored"}
                ]}
              />
            </.form>

            <div :if={MapSet.size(@selected_ids) > 0} class="flex flex-wrap items-center gap-3">
              <.button
                variant="secondary"
                size="sm"
                phx-click="bulk-status"
                phx-value-status="resolved"
              >
                Resolve selected
              </.button>
              <.button
                variant="secondary"
                size="sm"
                phx-click="bulk-status"
                phx-value-status="ignored"
              >
                Ignore selected
              </.button>
            </div>
          </div>
        </div>

        <div class="overflow-hidden bg-white">
          <table class="w-full divide-y divide-zinc-200 text-sm">
            <thead class="hidden bg-slate-50 text-left text-[11px] font-semibold uppercase tracking-[0.16em] text-zinc-500 md:table-header-group">
              <tr>
                <th class="w-12 px-4 py-3.5"></th>
                <th class="px-4 py-3.5">Issue</th>
                <th class="px-4 py-3.5">Assignee</th>
                <th class="px-4 py-3.5">Level</th>
                <th class="px-4 py-3.5">Status</th>
                <th class="px-4 py-3.5">Count</th>
                <th class="px-4 py-3.5">Last seen</th>
              </tr>
            </thead>
            <tbody id="issues" phx-update="stream" class="bg-white md:divide-y md:divide-zinc-100">
              <tr :if={@issue_count == 0} id="issues-empty-state">
                <td colspan="7" class="px-6 py-16">
                  <.empty_state
                    title={
                      if empty_unresolved_view?(@filter_form),
                        do: "No unresolved issues",
                        else: "No issues match these filters"
                    }
                    description={
                      if empty_unresolved_view?(@filter_form),
                        do: "Things are looking good. New grouped issues will appear here.",
                        else: "Try broadening your search."
                    }
                    icon={
                      if empty_unresolved_view?(@filter_form),
                        do: "hero-check-circle",
                        else: "hero-funnel"
                    }
                  />
                </td>
              </tr>
              <tr
                :for={{dom_id, issue} <- @streams.issues}
                id={dom_id}
                class="mb-3 block border border-zinc-200 bg-white align-top shadow-[0_1px_2px_rgba(15,23,42,0.05)] transition last:mb-0 hover:bg-sky-50/45 md:table-row md:border-0 md:shadow-none"
              >
                <td class="block px-4 py-3 md:table-cell md:py-4">
                  <div class="flex items-center justify-between gap-3 md:block">
                    <span class="text-[11px] font-semibold uppercase text-zinc-400 md:hidden">
                      Select
                    </span>
                    <input
                      type="checkbox"
                      checked={MapSet.member?(@selected_ids, issue.id)}
                      phx-click="toggle-select"
                      phx-value-id={issue.id}
                      class="h-4 w-4 rounded-sm border-zinc-300 text-sky-600 focus:ring-sky-500"
                    />
                  </div>
                </td>
                <td class="block border-t border-zinc-100 px-4 py-3 md:table-cell md:border-t-0 md:py-4">
                  <span class="mb-1 block text-[11px] font-semibold uppercase text-zinc-400 md:hidden">
                    Issue
                  </span>
                  <.link
                    navigate={~p"/projects/#{@project.slug}/issues/#{issue.id}"}
                    class="block space-y-1"
                  >
                    <p class="font-semibold text-zinc-950">{issue.title}</p>
                    <p class="break-words font-mono text-xs text-zinc-500">
                      {issue.culprit || "No culprit captured"}
                    </p>
                  </.link>
                </td>
                <td class="block border-t border-zinc-100 px-4 py-3 md:table-cell md:border-t-0 md:py-4">
                  <span class="mb-1 block text-[11px] font-semibold uppercase text-zinc-400 md:hidden">
                    Assignee
                  </span>
                  <%= if issue.assignee do %>
                    <div class="space-y-1">
                      <p class="text-sm font-medium text-zinc-950">{issue.assignee.name}</p>
                      <p class="break-all text-xs text-zinc-500">{issue.assignee.email}</p>
                    </div>
                  <% else %>
                    <span class="text-sm text-zinc-400">Unassigned</span>
                  <% end %>
                </td>
                <td class="inline-block border-t border-zinc-100 px-4 py-3 align-top md:table-cell md:border-t-0 md:py-4">
                  <span class="mb-1 block text-[11px] font-semibold uppercase text-zinc-400 md:hidden">
                    Level
                  </span>
                  <.badge kind={issue.level}>{issue.level}</.badge>
                </td>
                <td class="inline-block border-t border-zinc-100 px-4 py-3 align-top md:table-cell md:border-t-0 md:py-4">
                  <span class="mb-1 block text-[11px] font-semibold uppercase text-zinc-400 md:hidden">
                    Status
                  </span>
                  <.badge kind={issue.status}>{issue.status}</.badge>
                </td>
                <td class="block border-t border-zinc-100 px-4 py-3 md:table-cell md:border-t-0 md:py-4">
                  <span class="mb-1 block text-[11px] font-semibold uppercase text-zinc-400 md:hidden">
                    Count
                  </span>
                  <div class="flex items-center gap-3">
                    <div>
                      <p class="font-medium text-zinc-800">{issue.occurrence_count} total</p>
                      <p class="text-xs text-zinc-500">
                        {Enum.sum(Map.get(@issue_trends, issue.id, []))} in 7 days
                      </p>
                    </div>
                    <.sparkline
                      values={Map.get(@issue_trends, issue.id, List.duplicate(0, 7))}
                      kind={to_string(issue.level)}
                      label={"7-day trend for #{issue.title}"}
                    />
                  </div>
                </td>
                <td class="block border-t border-zinc-100 px-4 py-3 md:table-cell md:border-t-0 md:py-4">
                  <span class="mb-1 block text-[11px] font-semibold uppercase text-zinc-400 md:hidden">
                    Last seen
                  </span>
                  <.relative_time at={issue.last_seen_at} />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <.modal id="issues-shortcuts-modal" open={@shortcuts_modal_open} title="Keyboard shortcuts">
        <div class="space-y-3">
          <.shortcut_row keys="R" label="Resolve selected issues" />
          <.shortcut_row keys="I" label="Ignore selected issues" />
          <.shortcut_row keys="G then I" label="Go to issues" />
          <.shortcut_row keys="G then L" label="Go to logs" />
          <.shortcut_row keys="G then M" label="Go to metrics" />
          <.shortcut_row keys="?" label="Show shortcuts" />
        </div>
        <:actions>
          <.button type="button" variant="ghost" phx-click="close-shortcuts">Close</.button>
        </:actions>
      </.modal>
    </Layouts.app>
    """
  end

  @impl true
  def mount(%{"slug" => slug} = params, _session, socket) do
    user = socket.assigns.current_scope.user

    case Projects.get_project_for_user_by_slug(user, slug) do
      nil ->
        {:ok, push_navigate(socket, to: ~p"/projects")}

      project ->
        if connected?(socket), do: Projects.subscribe_to_issues(project)

        filters = normalize_filters(params)
        issues = Projects.list_error_events(project, filters)

        issue_trends = Projects.issue_occurrence_trends(Enum.map(issues, & &1.id))

        {:ok,
         socket
         |> assign(:project, project)
         |> assign(
           :can_manage_project?,
           user.role == :admin || Teams.team_admin?(user, project.team)
         )
         |> assign(:sidebar, AppShell.build(user, project: project, section: :issues))
         |> assign(:filter_form, to_form(filters, as: :filters))
         |> assign(:selected_ids, MapSet.new())
         |> assign(:shortcuts_modal_open, false)
         |> assign(:issue_count, length(issues))
         |> assign(:issue_trends, issue_trends)
         |> stream(:issues, issues)}
    end
  end

  @impl true
  def handle_event("filter", %{"filters" => filters}, socket) do
    issues = Projects.list_error_events(socket.assigns.project, filters)
    issue_trends = Projects.issue_occurrence_trends(Enum.map(issues, & &1.id))

    {:noreply,
     socket
     |> assign(:filter_form, to_form(filters, as: :filters))
     |> assign(:selected_ids, MapSet.new())
     |> assign(:issue_count, length(issues))
     |> assign(:issue_trends, issue_trends)
     |> stream(:issues, issues, reset: true)}
  end

  def handle_event("toggle-select", %{"id" => id}, socket) do
    selected_ids =
      socket.assigns.selected_ids
      |> toggle_integer(id)

    {:noreply, assign(socket, :selected_ids, selected_ids)}
  end

  def handle_event("bulk-status", %{"status" => status}, socket) do
    bulk_update_selected(socket, status)

    {:noreply, socket |> assign(:selected_ids, MapSet.new()) |> reload_issues()}
  end

  def handle_event("shortcut", %{"key" => "r"}, socket) do
    bulk_update_selected(socket, "resolved")

    {:noreply, socket |> assign(:selected_ids, MapSet.new()) |> reload_issues()}
  end

  def handle_event("shortcut", %{"key" => "i"}, socket) do
    bulk_update_selected(socket, "ignored")

    {:noreply, socket |> assign(:selected_ids, MapSet.new()) |> reload_issues()}
  end

  def handle_event("shortcut", %{"key" => "g i"}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/projects/#{socket.assigns.project.slug}/issues")}
  end

  def handle_event("shortcut", %{"key" => "g l"}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/projects/#{socket.assigns.project.slug}/logs")}
  end

  def handle_event("shortcut", %{"key" => "g m"}, socket) do
    {:noreply, push_navigate(socket, to: ~p"/projects/#{socket.assigns.project.slug}/metrics")}
  end

  def handle_event("shortcut", %{"key" => "help"}, socket) do
    {:noreply, assign(socket, :shortcuts_modal_open, true)}
  end

  def handle_event("shortcut", _params, socket), do: {:noreply, socket}

  def handle_event("close-shortcuts", _params, socket) do
    {:noreply, assign(socket, :shortcuts_modal_open, false)}
  end

  @impl true
  def handle_info({:error_event_updated, _error_event}, socket) do
    {:noreply, reload_issues(socket)}
  end

  def handle_info({:error_events_updated, _ids}, socket) do
    {:noreply, reload_issues(socket)}
  end

  defp reload_issues(socket) do
    filters = socket.assigns.filter_form.params || normalize_filters(%{})
    issues = Projects.list_error_events(socket.assigns.project, filters)
    issue_trends = Projects.issue_occurrence_trends(Enum.map(issues, & &1.id))

    socket
    |> assign(:issue_count, length(issues))
    |> assign(:issue_trends, issue_trends)
    |> stream(:issues, issues, reset: true)
  end

  defp bulk_update_selected(socket, status) do
    selected_ids = MapSet.to_list(socket.assigns.selected_ids)

    if selected_ids != [] do
      Projects.bulk_update_error_event_status(
        socket.assigns.project,
        selected_ids,
        String.to_existing_atom(status),
        socket.assigns.current_scope.user
      )
    end
  end

  defp normalize_filters(params) do
    %{
      "search" => Map.get(params, "search", ""),
      "level" => Map.get(params, "level", "all"),
      "status" => Map.get(params, "status", "unresolved")
    }
  end

  defp toggle_integer(set, id) do
    id = String.to_integer(id)
    if MapSet.member?(set, id), do: MapSet.delete(set, id), else: MapSet.put(set, id)
  end

  defp empty_unresolved_view?(form) do
    params = form.params || %{}

    Map.get(params, "search", "") == "" and
      Map.get(params, "level", "all") == "all" and
      Map.get(params, "status", "unresolved") == "unresolved"
  end

  attr :keys, :string, required: true
  attr :label, :string, required: true

  defp shortcut_row(assigns) do
    ~H"""
    <div class="flex items-center justify-between gap-4">
      <span class="text-sm text-zinc-600">{@label}</span>
      <kbd class="rounded-sm border border-zinc-200 bg-slate-50 px-2 py-1 font-mono text-xs text-zinc-700">
        {@keys}
      </kbd>
    </div>
    """
  end
end
