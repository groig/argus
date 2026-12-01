# Argus

Argus is a self-hosted error tracker and log ingester built with Elixir, Phoenix, and LiveView. It accepts Sentry-compatible payloads, groups errors into issues, stores raw events and logs, and exposes an internal UI for triage, project management, and access control.

Each deployment hosts one internal workspace. Admins add users, by invitation link or with a password they set, teams own projects, LiveView powers the UI, and notification delivery runs after the main write path so ingest stays responsive.

## Screenshots

### Team overview

![Argus team overview](docs/screenshots/dashboard.png)

### Issue detail

![Argus issue detail](docs/screenshots/issue-detail.png)

### Log detail

![Argus log detail](docs/screenshots/log-detail.png)

### Metrics

![Argus metrics dashboard](docs/screenshots/metrics.png)

## Quick Start

For local development:

1. Install Elixir, Erlang/OTP, and PostgreSQL. The versions used by CI are Elixir 1.19.5, Erlang/OTP 28.3.1, and PostgreSQL 17. The default development database credentials are documented in the [contribution guide](CONTRIBUTING.md#development-environment).

2. Install dependencies and prepare the database:

   ```bash
   mix setup
   ```

3. Start the server:

   ```bash
   mix phx.server
   ```

4. Visit `http://localhost:4000`.

For a production or container install, use the [Docker Compose quick install](docs/deployment.md#quick-docker-compose-install).

## Seeded Access

`mix setup` runs the seeds and creates:

- admin email: `admin@argus.local`
- password: `changeme123`

The seed also creates:

- team: `Engineering`
- project: `My First Project`

The project DSN key is printed to stdout when the seeds run.

## Included Today

- Sentry `store` and `envelope` ingestion
- error grouping by fingerprint
- raw occurrences for event-level debugging
- separate log storage with live tail support
- Sentry metrics ingestion with charts and raw metric point inspection
- users, teams, projects, invitations, and issue assignment
- admin user management that works without email: shareable invitation links, admin-set passwords, team assignment on creation
- email notifications and optional webhooks for issue lifecycle and manual action events
- Markdown API for coding agents, with personal API tokens and scoped OAuth access: read, resolve, and ignore issues

## Connect Switchboard with OAuth

1. Sign in to Argus as a global admin. Open **Admin → OAuth clients** and register a client named **Switchboard**.
2. Enter `https://switchboard.example.com/connections/argus/callback` as the redirect URI. If Switchboard uses a different host or callback path, register its actual HTTPS callback URL. Enter one URI per line. Argus compares the full string, including its path, query, and trailing slash.
3. Copy the client ID and secret from the registration confirmation. Set `ARGUS_OAUTH_CLIENT_ID` and `ARGUS_OAUTH_CLIENT_SECRET` in the Switchboard deployment. Argus shows the secret once and stores its hash.

### Provider endpoints

| Endpoint | Purpose |
| --- | --- |
| `GET /.well-known/oauth-authorization-server` | Discover the issuer, endpoints, grants, scopes, PKCE method, and client authentication methods. The issuer uses the configured Argus URL (`PHX_HOST` in production). |
| `GET /oauth/authorize` | Send the browser here with `response_type=code`, `client_id`, `redirect_uri`, `state`, `code_challenge`, `code_challenge_method=S256`, and the desired space-separated `scope`. The user signs in and chooses **Permitir** or **Cancelar**. The callback receives the original `state` and Argus issuer (`iss`) with a `code` or `error`. Switchboard must verify the returned state. |
| `POST /oauth/token` | Exchange an authorization code with `grant_type=authorization_code`, `code`, and `code_verifier`. When sent, `redirect_uri` must exactly match the authorization request. Renew with `grant_type=refresh_token` and `refresh_token`. Replace the stored refresh token after each successful renewal and serialize refreshes for each connection. |
| `POST /oauth/revoke` | Send `token` with an access or refresh token to revoke its family. The endpoint returns `200` for an unknown or already revoked token. |

Send token and revocation requests as `application/x-www-form-urlencoded` and authenticate with HTTP Basic (`client_secret_basic`) or with `client_id` and `client_secret` in the form (`client_secret_post`). The token endpoint allows 60 requests per minute per directly connected peer IP on each Argus instance and returns `429` with `Retry-After` at the limit.

| Scope | `/api/v1` access |
| --- | --- |
| `errors:read` | Read projects, issues, occurrences, and the current account (`/me`). This is the default scope. |
| `errors:write` | Resolve and ignore issues. Request both scopes for read and write access. |

Send `Authorization: Bearer <access_token>` for API requests. Argus applies the user's existing project permissions and returns `403 insufficient_scope` if the token lacks the required scope. Personal API tokens retain their existing access. See the [agent API guide](docs/llms.txt) for the available operations.

Authorization codes expire after **5 minutes** and can be exchanged once. Access tokens expire after **1 hour**. Refresh tokens expire after **30 days** and rotate on each use. Reusing a rotated refresh token revokes every credential in that family. Under **Settings → Aplicaciones conectadas**, a user can see each app's scopes and last use and revoke all their grants to the app.

The provider follows the [OAuth 2.1 draft](https://datatracker.ietf.org/doc/draft-ietf-oauth-v2-1/) with [PKCE](https://www.rfc-editor.org/rfc/rfc7636), [server metadata](https://www.rfc-editor.org/rfc/rfc8414), and [token revocation](https://www.rfc-editor.org/rfc/rfc7009).

## Documentation

- [Architecture and Design](docs/architecture.md)
- [Deployment Guide](docs/deployment.md) - release and Docker/container deployment
- [Operations Guide](docs/operations.md)
- [Production Runbook](docs/production.md)
- [Backup and Recovery Playbook](docs/backup-recovery.md)
- [Testing Guide](docs/testing.md)
- [Agent API (llms.txt)](docs/llms.txt) - point your coding agent at `https://<your-argus-host>/llms.txt` to read issues from Argus
- [Contribution Guide](CONTRIBUTING.md)

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for local setup, testing, and pull request guidance.

## Common Commands

Run the full test suite:

```bash
mix test
```

Run the full precommit gate:

```bash
mix precommit
```

Reset the database locally:

```bash
mix ecto.reset
```

Refresh the README screenshots locally:

```bash
bin/screenshots
```

## Development Notes

- Dev mail preview is available at `http://localhost:4000/dev/mailbox`
- Optional issue webhooks are configured per project from the project settings page
- Logs can be rate-limited globally through `config :argus, Argus.Logs.RateLimiter, ...`
- `bin/screenshots` uses the local `chromium` and `chromedriver` binaries and seeds a dedicated screenshot workspace instead of dropping your dev database

## Out of Scope Today

- performance monitoring
- release health
- source maps
- code snippet syntax highlighting
- alert rules and integrations beyond per-project issue webhooks

## License

See [LICENSE](LICENSE).
