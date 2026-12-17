# Argus

Self-hosted, Sentry-compatible error tracker and log ingester: Phoenix 1.8, LiveView 1.1, Postgres. Public AGPL repo: no organization, host, people or customer names in code, docs, fixtures or commits (use `example.com`). Read `docs/architecture.md` before changing ingest, grouping or notifications, and `docs/testing.md` before adding a new kind of test.

## Working here

- Run, fix and rerun focused tests freely (`mix test path/to/file_test.exs`, `mix test --failed`). Before handing off, run `mix precommit`: compile with warnings as errors, unlock unused deps, format, full suite. CI runs the same, then fails on uncommitted formatted or generated files.
- Pushes to `main` and `v*` tags publish the Docker image. Stop and ask before pushing, tagging or opening a PR, and when a change needs a decision the docs don't cover.

## Project rules

- **Ingest stays fast and clean.** `Argus.Ingest.Scrubber` filters credentials before anything is grouped, stored, logged or notified; new payload fields go through it. Notifications (email, webhooks) run on `Argus.TaskSupervisor` after the write, never inside the ingest request. There is no durable job queue on purpose; don't add Oban without asking.
- **Lifecycle comes from the transaction.** `Projects.upsert_issue_and_occurrence/3` returns `:created | :reopened | :updated | :duplicate`; ingest notifications fire only for `:created` and `:reopened`. Resolved issues reopen on a new occurrence, ignored ones stay ignored, duplicate `event_id`s change nothing.
- **Access is per team.** Non-admins see only their teams' projects in the UI, the agent API (`/api/v1`) and OAuth-issued tokens alike. Filter through the scope's user, never by trusting a project id from the request.
- **`docs/llms.txt` is the agent API guide**, served at `/llms.txt` (a test compares them). Update it with any `/api/v1` change.
- **Routes:** signed-in LiveViews go in `live_session :authenticated`; login, invitation and password-reset screens in `live_session :public`. There is no self-registration.
- **UI:** Tailwind with the project's own components (`core_components.ex`, `app_shell.ex`); daisyUI isn't loaded.

## Phoenix 1.8 / LiveView gotchas

Trimmed from the `phx.new` template; the project rules above win.

- Pages render inside a layout component (`<Layouts.app flash={@flash} current_scope={@current_scope}>`); `<.flash_group>` belongs to the layouts.
- The signed-in person is `@current_scope.user`; there is no `@current_user`. Context functions take the scope first. A missing `current_scope` assign means the route is in the wrong `live_session` or the layout didn't get it.
- Each `live_session` name appears once in the router: add routes to the existing block for their access level. A `scope` already aliases the web module (`live "/x", XLive`).
- HEEx: `{...}` for values in attributes and bodies; `<%= ... %>` only around block constructs (`if`, `case`, `for`) in bodies. Several classes: `class={["a", @on && "b", if(@x, do: "c", else: "d")]}`. No `else if` (use `cond` or `case`). Comments are `<%!-- --%>`. Literal `{`/`}` in code samples need `phx-no-curly-interpolation` on the parent tag.
- Forms: assign `to_form(...)` in the LiveView and render `<.form for={@form} id="...">` with `<.input field={@form[:name]}>`. Never hand a changeset to the template or use `let={f}`. A `class` on `<.input>` replaces its default classes.
- Icons are `<.icon name="hero-...">`, not Heroicons modules.
- Streams: the container has an id and `phx-update="stream"`; children take their id from `@streams.name`. Streams can't be enumerated or counted: refetch and `stream(..., reset: true)` to filter, keep counts in an assign, and `stream_insert` an item again when an assign changes how it renders.
- JS: only the `app.js` and `app.css` bundles exist (import vendor code there). Template scripts are colocated hooks (`<script :type={Phoenix.LiveView.ColocatedHook} name=".Name">`, name starting with `.`); no other `<script>` tags. A `phx-hook` element needs a unique id, plus `phx-update="ignore"` if the hook owns its DOM. Return or rebind the socket from `push_event/3`.
- Tailwind v4: no `tailwind.config.js`; keep the `@import "tailwindcss" source(none)` and `@source` lines in `assets/css/app.css`.
- Gone: `live_redirect`/`live_patch` (use `<.link navigate|patch>`, `push_navigate`/`push_patch`), `phx-update="append|prepend"`, `Phoenix.View`, `Phoenix.HTML.form_for`, `~E`.
- Ecto: text columns are `:string` fields; fields the program sets (`user_id`, owner ids) are never in `cast`; `validate_number/3` has no `:allow_nil`; structs don't support `struct[:field]` (use `.field`, or `get_field/2` on changesets); preload what templates use. Create migrations with `mix ecto.gen.migration name`.
- HTTP is `Req` (already a dependency); don't add another client.
- Tests: `Phoenix.LiveViewTest` with `element/2` and `has_element?/2` on DOM ids you add, not raw HTML or copy. Start processes with `start_supervised!/1`; synchronize with `Process.monitor/1` plus `assert_receive {:DOWN, ...}`, or `:sys.get_state/1`, never `Process.sleep/1`.

<!-- phoenix-gen-auth-start -->
<!-- phoenix-gen-auth-end -->
