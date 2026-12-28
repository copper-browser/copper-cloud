# Changelog

Newest first. Each release also has fuller notes in `docs/vX.Y.Z.md`.

## 0.14.1

History sync and access hardening ([notes](docs/v0.14.1.md)). No migrations; a binary swap either way.

- **Access mode fails closed**: a `server_settings.access_mode` row that is neither `open` nor
  `directory` now makes the gate answer 500 (like an unreadable database) instead of silently
  re-opening the instance to the shared instance key.
- **History sync no longer skips rows**: when two devices pushed history at the same time, a third
  device's pull cursor could move past rows that were still being committed and never fetch them.
  Pushes of one user now commit in `seq` order. Rows skipped earlier need a pull from `since=0`.
- **Every saved write is announced**: a doc `PUT`, a doc restore or a history push whose client
  hung up at the wrong moment could be stored without its `doc` / `history` event; these writes now
  finish and publish like history deletes do.
- **Staged Jev guard**: `PUT /admin/api/intelligence` / `copper-cloud intelligence set` refuse a
  `jev_override` with neither emails nor `min_version` (use `min_version "0"` for every Copper)
  and an override without a primary `jev` to fall back to (`400`).
- **Password hashing stays memory-bounded** when clients hang up: a hash keeps its slot until it is
  done, on user and admin sign-in alike.
- **Signed-out devices lose their open canvases**: a canvas WebSocket closes (`1001`) within 10 s of
  its session ending (device removed, sign-out, password change or reset).
- **Pairing codes end with the sessions**: a password change or reset, signing out everywhere,
  disabling the user and revoking an agent integration now also delete the unused codes.
- **Gate keys end with their device**: in `directory` mode, removing a device revokes the access key
  minted for it, and pairing or SSO on the same device replaces its previous key.
- **`copper-cloud admin delete-user`** also deletes the access keys and legacy canvas invites
  addressed to the person, like the portal does.
- **Canvas proxy**: a path the HTTP client would rewrite (`..` segments) is a `404` instead of being
  forwarded to Canvas Cloud.
- **One device-delete cascade**: `DELETE /v1/devices/{id}` and `DELETE /admin/api/devices/{id}`
  share `auth::remove_device` (sessions, `tabs:<id>` doc + revisions, agent link + tokens).
- **Portal**: the AI keys page shows and edits the staged Jev and the Agent Telemetry collector.
- **Addon people lists** take the documented 5,000 emails: `PATCH /admin/api/addons/{id}` accepts
  bodies up to 2 MiB (it answered `413` above 16 KiB, around 500 people).
- **Faster encryption on ARM**: aarch64 builds use the CPU's AES instructions where it has them.

## 0.14.0

Staged Jev rollout, automatic fallback payload, and explicit Agent Telemetry collector configuration
([notes](docs/v0.14.0.md), `0017_intelligence_jev_rollout`). Additive migration; upgrading from
0.13.x is a binary swap.

- **Staged Jev override** (`GET /v1/intelligence`, `PUT /admin/api/intelligence`,
  `copper-cloud intelligence set --jev-override-*` / `clear --jev-override`): optional alternate
  System One key/endpoint/model gated by account email list and/or minimum client version
  (`User-Agent: Copper/<ver>`, failing closed when absent or older), automatically attaching the
  primary `jev` block as `jev.fallback` for upgraded Coppers.
- **Explicit Agent Telemetry collector** (`--telemetry-endpoint`, `--telemetry-key-file`,
  `clear --telemetry`): optional `"telemetry": {"endpoint", "key"}` block served on
  `GET /v1/intelligence` (envelope-encrypted at rest, masked in admin views).
- **Version observability**: `intelligence.read` audit rows and request logs now record
  `client_version` and `jev_override`.

## 0.13.1

Device agent relay fixes ([notes](docs/v0.13.1.md)). No migrations; a binary swap either way.

- A pending request is sent again (same id, the time it has left) on every stream the phone
  opens, so a stream that dies mid-call no longer leaves the agent waiting out the 200 s
  deadline; the call fails after 15 s offline as before
  ([re-delivery](docs/api.md#get-v1melinksidframes--sse-mailbox)).
- At most 8 calls in flight per link; one more answers at once, `isError: true`, "Copper on
  <device> is busy with other calls; try again shortly." (status `busy`).
- Each relayed call waits in its own task: it ends at its deadline whether or not the agent reads
  its SSE answer; a slow reader loses progress notifications beyond 32 (never the response) and
  never holds up a frames POST or other calls.
- Disabling or deleting a user closes their phones' streams with `revoked`, fails their calls in
  flight (status `user_revoked`) and drops their rate limits: at once from the admin API, within
  10 s from `copper-cloud admin disable-user` / `delete-user`.

## 0.13.0

Agents can use a person's Copper for iOS through the cloud ([notes](docs/v0.13.0.md)). One new
migration (`0016_device_agent`); upgrading from 0.12.x is a binary swap.

- **Device agent relay** (`/v1/info` feature `device_agent`, [api.md](docs/api.md#device-agent-relay)):
  - device side (gate + session): `POST`/`GET /v1/me/links`, `GET`/`DELETE /v1/me/links/{id}`,
    the SSE mailbox `GET /v1/me/links/{id}/frames` and its upload
    `POST /v1/me/links/{id}/frames` (body up to 32 MiB), agent tokens
    `POST`/`GET /v1/me/agent-tokens` and `DELETE /v1/me/agent-tokens/{id}`;
  - agent side (no gate header, `Authorization: Bearer cat_…`): `GET /v1/agent/status` and
    `POST /v1/agent/mcp` — MCP Streamable HTTP (stateless) with JSON or SSE answers, 10 s
    keepalive comments, progress notifications, `cancel` to the device on a 200 s deadline or
    when the agent goes away, and an immediate answer when Copper is not open; 600
    requests/minute per token.
- Deleting a device (`DELETE /v1/devices/{id}`, admin API too) turns off its link and agent
  tokens.
- New metrics: `device_agent_streams`, `device_agent_calls_total{status}`,
  `agent_rate_limited_total`; one `agent call` log line per call, never arguments or results.

## 0.12.0 and earlier

See [v0.12.0](docs/v0.12.0.md) · [v0.11.1](docs/v0.11.1.md) · [v0.11.0](docs/v0.11.0.md) ·
[v0.10.0](docs/v0.10.0.md) · [v0.9.0](docs/v0.9.0.md) · [v0.8.1](docs/v0.8.1.md) ·
[v0.8.0](docs/v0.8.0.md) · [v0.7.0](docs/v0.7.0.md) · [v0.6.0](docs/v0.6.0.md) ·
[v0.5.0](docs/v0.5.0.md) · [v0.4.0](docs/v0.4.0.md) · [v0.3.0](docs/v0.3.0.md).
