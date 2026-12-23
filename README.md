# PlaceOS Staff API

[![Build](https://github.com/PlaceOS/staff-api/actions/workflows/build.yml/badge.svg)](https://github.com/PlaceOS/staff-api/actions/workflows/build.yml)
[![CI](https://github.com/PlaceOS/staff-api/actions/workflows/ci.yml/badge.svg)](https://github.com/PlaceOS/staff-api/actions/workflows/ci.yml)
[![Changelog](https://img.shields.io/badge/Changelog-available-github.svg)](/CHANGELOG.md)

Service for integrating [PlaceOS](https://placeos.com/) with the workplace.

## Environment

These environment variables are required for configuring an instance of Staff API

```console
SG_ENV=production

# Database config:
PG_DATABASE_URL=postgresql://user:password@hostname/placeos?max_pool_size=5&max_idle_pool_size=5

# Public key for decrypting and validating JWT tokens
JWT_PUBLIC=base64-public-key  #same one used by PlaceOS rest-api

# Redis, signals are published here for drivers and frontends to consume
REDIS_URL=redis://redis:6379
```

### Optional

```console
# Default Timezone
STAFF_TIME_ZONE=Australia/Sydney #default to UTC if not provided

# Sentry monitoring
SENTRY_DSN=<sentry dsn>

# Logstash log ingest
LOGSTASH_HOST=example.com
LOGSTASH_PORT=12345
```

### Domain isolation

Staff API uses the authenticated request domain for its calendar context, including
email-domain tenant variants and delegated credentials.

Configure the authority's `config.org_zone` to bound spaces and zones to that tree.
Without it, the API uses ownership only when the organisation has exactly one
PlaceOS domain and every owned room's zone references belong to that organisation.
Missing or ambiguous ownership returns HTTP 501 with an `org_zone` configuration
message. Unowned rooms and zones are excluded from the ownership fallback.

`PLACE_TENANCY_ENFORCE=true` enables tenant-administration isolation after domain
organisation ownership has been assigned. It defaults to false during rollout.
Authority grants cover one domain; organisation and partner grants cover their
respective domains. Each request requires the matching grant operation or Manage,
alongside its existing JWT scope and admin requirements. Management partner staff
organisations retain cluster administration; customer organisations do not.

## Scopes

Tokens and API keys need the `public` scope, or the scope of the controller being
requested. Add `.read` (GET requests) or `.write` (everything else) to limit a scope,
i.e. `events.read`; without a suffix it grants both.

| Scope | Routes under `/api/staff/v1` |
|---|---|
| `public` | everything |
| `staff` | `/people` |
| `asset_categories`, `asset_purchase_orders`, `asset_types`, `assets`, `bookings`, `calendars`, `desks`, `events`, `groups`, `guests`, `place`, `spaces`, `surveys`, `teams`, `tenants`, `users` | the path of the same name |
| `guest` | a visitor's token, limited to their own event, booking and guest record. Not the same as `guests` |

* Scopes only limit a token: the user still needs permission to do what they request.
* `clashing-assets` requests are POSTs, but only need read access.
* A scoped API key also needs `users.read` to connect to the MCP server.
* The scope is the controller's name (`Utils::ResourceScopes`), so new controllers have one
  by default. The OAuth application has to be allowed to request it.

## MCP Server

The API is also available to LLM clients (Claude Code, Claude Desktop, VS Code,
Cursor, ...) as an [MCP](https://modelcontextprotocol.io) server at
`/api/staff/v1/mcp`, using the Streamable HTTP transport.

```shell
claude mcp add --transport http placeos-staff https://<your-placeos-domain>/api/staff/v1/mcp
```

* **Signing in:** the client signs the user in through PlaceOS (OAuth with PKCE and
  a consent screen, served by auth). Tokens are refreshed automatically. Headless
  agents can send an API key instead, e.g. `--header "X-API-Key: <key>"`.
* **Tools:** each API resource (bookings, events, guests, calendars, ...) is a toolbox.
  The model opens the toolboxes it needs, which keeps its context small. Calls run as
  the signed in user, with their permissions.
* **Exposure:** the health check, user photos and the event change notifications used
  by drivers are not exposed (`@[AC::MCP(hide: true)]`).
* **Tool descriptions:** they come from the source code comments on the controllers
  and routes, so keep them accurate. The Docker build generates `mcp.yml` and ships
  it with the binary (`staff-api --mcp=mcp.yml`; override the location with
  `MCP_DESCRIPTION_PATH`). The model's instructions are in `src/mcp.cr`.
* **Cards:** booking, showing and searching tools render MCP Apps cards from `cards/`
  (`@[AC::MCP(ui:)]`). Set `MCP_PREVIEW_PATH` (i.e. `/api/staff/v1/mcp/preview`) in
  development to try them in action-controller's card previewer. Release builds, such as
  the Docker image, leave it out: its pages are served without authentication. Browser tests: see [e2e/README.md](e2e/README.md).

## Contributing

See [`CONTRIBUTING.md`](./CONTRIBUTING.md).
