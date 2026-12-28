# Admin API (the portal's contract)

The admin portal (`portal/`, a Next.js static export embedded in the binary and served from
`/`) talks to the server only through `/admin/api/*`. This document is the complete
contract. Everything here is JSON over the same TLS listener as `/v1`.

The admin API is **not** behind the instance gate (`X-Copper-Instance` is ignored here) — it
has its own accounts (`admins` table, created with `copper-cloud admin create-admin` or by
`install.sh` / Terraform) and its own cookie sessions.

## Conventions

### Session cookie

`POST /admin/api/login` sets:

```
Set-Cookie: cc_admin=<43-char token>; Path=/admin; HttpOnly; Secure; SameSite=Strict; Max-Age=604800
```

* `Secure` is omitted only when the server runs with `tls.mode = "off"` (plain HTTP behind a
  proxy / local dev).
* Sessions last **7 days** from login (absolute, not sliding). The DB stores only
  SHA-256(token).
* The browser sends it automatically on same-origin requests to `/admin/...`; JS cannot read
  it. Use `credentials: 'same-origin'` (the default for same-origin `fetch`).
* Missing / unknown / expired cookie → `401 {"error":"admin_session"}`. The portal should
  route to `/login` on any 401 from anything except `POST login` itself.

### CSRF header (required on every non-GET request)

Every `POST`, `PUT`, `PATCH`, `DELETE` (including `login` and `logout`) must carry:

```
X-Requested-With: copper-cloud-portal
```

Without it → `403 {"error":"csrf","message":"forbidden"}`. `GET`/`HEAD` do not need it (it
is harmless to always send it).

```ts
async function api<T>(path: string, init: RequestInit = {}): Promise<T> {
  const res = await fetch(`/admin/api/${path}`, {
    credentials: 'same-origin',
    ...init,
    headers: {
      'X-Requested-With': 'copper-cloud-portal',
      ...(init.body ? { 'Content-Type': 'application/json' } : {}),
      ...init.headers,
    },
  });
  if (res.status === 401 && path !== 'login') location.href = '/login';
  if (!res.ok) throw await res.json(); // {error, message}
  return res.json();
}
```

### Errors

Always `{"error": "<code>", "message": "<human text>"}`:

| Status | `error` | When |
|---|---|---|
| 400 | `bad_request` | invalid JSON / field (the `message` says which) |
| 401 | `admin_session` | no / bad / expired cookie |
| 401 | `credentials` | wrong email or password (`login`, `password`) |
| 403 | `csrf` | missing `X-Requested-With: copper-cloud-portal` |
| 404 | `not_found` | unknown id or unknown `/admin/api/...` route |
| 413 | `payload_too_large` | body over 16 KiB (addon `PATCH`: 2 MiB) |
| 409 | `version_exists` | addon upload: that version is stored with other contents ([Addons](#addons)) |
| 413 | `payload_too_large` | addon upload over `limits.max_addon_bytes` (default 16 MiB) |
| 415 | `unsupported_media_type` | addon upload not sent as `application/zip` |
| 429 | `rate_limited` | `login` rate limit (`Retry-After: 60`) |
| 500 | `internal` | server bug / database failure |

### Pagination (every list endpoint)

Query: `?limit=` (default **100**, clamped to 1…**500**) and `?offset=` (default 0). Lists are
sorted **newest first**. Response envelope:

```json
{ "items": [ … ], "total": 42, "limit": 100, "offset": 0 }
```

`total` is the number of rows matching the filters (ignoring limit/offset).

**Exception (0.9.0):** `GET integrations` and `GET integrations/{id}/devices` answer a plain
JSON array, without the envelope or `limit`/`offset`. They are small lists, and the
cross-client contract fixes their shape.

### Types

* Timestamps: RFC 3339 UTC strings (`"2026-10-01T18:04:05.123Z"`), `null` when absent.
* IDs: UUID strings.
* Request bodies: JSON, ≤ 16 KiB (addon `PATCH`: 2 MiB), `Content-Type` optional.

### Audit

Every mutation (login, logout, password, settings, AI keys, key create/revoke, user update /
delete / reset-password, device delete, canvas delete, Canvas Cloud link set / remove / test,
pairing-code revoke, SSO providers and settings, agent integrations) writes an
`admin_audit` row, readable with `GET audit`. Users fetching the AI keys are recorded too
(`intelligence.read`).

---

## Session

### `POST /admin/api/login`

Rate limited per client IP (`limits.auth_per_minute`, default 10/min — a separate bucket from
`/v1/auth`).

```json
// request
{ "email": "admin@cloud.example.com", "password": "…" }
// 200 (+ Set-Cookie: cc_admin=…)
{
  "admin": {
    "id": "0192f1c4-…",
    "email": "admin@cloud.example.com",
    "created_at": "2026-10-01T17:00:00Z",
    "last_login_at": "2026-10-01T18:04:05Z"
  }
}
```

Wrong email or password → `401 {"error":"credentials"}` (constant-time; does not reveal which).
Emails are case-insensitive.

### `POST /admin/api/logout`

Deletes the current session (if any) and clears the cookie. Always `200 {"ok": true}`.

### `GET /admin/api/me`

```json
{
  "admin": { "id": "…", "email": "admin@cloud.example.com", "created_at": "…", "last_login_at": "…" },
  "session": { "created_at": "…", "expires_at": "…" }
}
```

### `POST /admin/api/password` — change the signed-in admin's password

```json
// request
{ "old": "current password", "new": "at least 10 characters" }
// 200 — every OTHER session of this admin is revoked
{ "ok": true, "revoked_sessions": 1 }
```

Wrong `old` → `401 {"error":"credentials"}` (the portal should show an inline error, not
redirect — check the code). `new` shorter than 10 chars → `400`.

---

## Instance

### `GET /admin/api/overview`

```json
{
  "version": "0.8.1 (abc1234)",
  "uptime_s": 86400,
  "access_mode": "directory",
  "allow_signup": true,
  "counts": {
    "users": 12,
    "devices": 19,
    "canvases": 15,
    "access_keys": 7,
    "live_rooms": 2,
    "live_peers": 3
  },
  "public_url": "cloud.example.com:443",
  "tls": { "mode": "self-signed", "fingerprint": "9f86d081…(64 hex)" }
}
```

* `counts.access_keys` = **active** keys (not revoked, not expired, not exhausted).
* `counts.canvases`, `counts.live_rooms`, `counts.live_peers` come from the linked Canvas
  Cloud (`GET /v1/apps/self/stats`, 5 s budget) and are `null` when no Canvas Cloud is linked
  or it does not answer.
* `tls.mode`: `"self-signed" | "acme" | "off"`; `fingerprint` is `null` for ACME (publicly
  trusted) or when no certificate file is readable.

### `GET /admin/api/settings`

```json
{
  "access_mode": "directory",
  "allow_signup": true,
  "instance_link_code": "copper-cloud://cloud.example.com:443/#k=<instance key>&fp=…",
  "instance_name": "Copper Cloud"
}
```

* `access_mode`:
  * `"open"` — anyone holding the shared **instance link code** may connect (and sign up if
    `allow_signup`); access keys also work.
  * `"directory"` — only **access keys** minted here pass the gate; the instance key is
    rejected. Signup requires an access key (and its email, if the key has one).
    `allow_signup` is ignored in this mode (holding a key implies permission).
* `allow_signup`: self-service signup in `open` mode (the very first user can always sign up).
* `instance_link_code`: the shared link code (works only in `open` mode). It is a secret —
  show it behind a "reveal" control. `null` if the TLS certificate is not readable.
* `instance_name` (0.9.0): the name on the `/start` onboarding page ("Join <name> on Copper
  Cloud"); default `"Copper Cloud"`.

### `PATCH /admin/api/settings`

```json
// request (every field optional)
{ "access_mode": "open", "allow_signup": false, "instance_name": "Example Inc" }
// 200 → same shape as GET settings
```

Invalid `access_mode` → `400`. The gate picks up a mode change within 5 seconds.
`instance_name`: at most 100 characters; `""` resets it to the default.

---

## Single sign-on (0.9.0+; older servers answer `404`)

Company sign-in for Coppers ([sso.md](sso.md)). The client secret is **write-only**: no
response or audit row ever contains it (`has_secret` says whether one is stored).

### `GET /admin/api/sso`

```json
{
  "enabled": true,
  "password_signin": true,
  "providers": [{
    "id": "google", "kind": "google", "name": "Google",
    "client_id": "123-abc.apps.googleusercontent.com", "has_secret": true,
    "issuer": null, "domains": ["example.com"], "auto_create": true, "enabled": true,
    "updated_at": "2026-10-19T12:00:00Z"
  }],
  "join_link": "copper-cloud://cloud.example.com:443/#sso=google&fp=…",
  "start_url": "https://cloud.example.com/start"
}
```

* `enabled`: at least one provider is enabled and usable (Google needs its secret).
* `providers`: every configured provider, enabled or not; `google` first.
* `join_link` / `start_url`: for the first usable provider; both `null` while there is none.
  The join link holds no secret (`fp` only on self-signed). With hybrid TLS both use
  `tls.domain`, without `fp`.

Every mutation below answers `200` with this same body.

### `PUT /admin/api/sso/providers/{id}`

```json
{
  "kind": "google",                 // or "oidc"
  "name": "Google",                 // optional: default "Google" / the id
  "client_id": "123-abc.apps.googleusercontent.com",
  "client_secret": "GOCSPX-…",      // optional: omitted or "" keeps the stored one
  "issuer": "https://example.okta.com",   // oidc only (https://), ignored for google
  "domains": ["example.com"],       // 1-50 email domains; "@" and case are normalized
  "auto_create": true,              // optional, default true
  "enabled": true                   // optional, default true
}
```

Creates or replaces the provider. `id`: 1-32 characters `a-z 0-9 - _`. `kind: "google"`
must use id `google`, and only it. Google requires a client secret the first time; for OIDC
it is optional (public client). `400 bad_request` on any invalid field. Audited as
`sso.provider.put`.

### `DELETE /admin/api/sso/providers/{id}`

Removes the provider and its identity links; accounts stay and can sign in another way.
Unknown → `404`. Audited as `sso.provider.delete`.

### `POST /admin/api/sso/providers/{id}/test`

```json
{ "ok": true, "checks": [
  { "name": "enabled", "ok": true, "detail": "enabled" },
  { "name": "client_secret", "ok": true, "detail": "stored (encrypted)" },
  { "name": "discovery", "ok": true, "detail": "token endpoint https://…" },
  { "name": "token_endpoint", "ok": true, "detail": "client id and secret accepted (the test code was rejected as expected)" }
] }
```

`discovery` appears for OIDC only. `token_endpoint` exchanges a dummy code: `invalid_grant`
means the id and secret were accepted, `invalid_client` / `unauthorized_client` means they
are wrong. Always `200` (`ok: false` with the failing check's `detail`); unknown provider →
`404`.

### `PATCH /admin/api/sso`

```json
{ "password_signin": false }
```

`false` refuses password signup/login for people (`403 password_signin_disabled`); admins are
unaffected. Audited as `sso.password_signin`.

---

## Agent integrations (0.9.0+)

Keys (`cai_…`) a trusted service uses with `POST /v1/agents/pair` to sign headless Coppers in
to allowed-domain users ([sso.md](sso.md#agent-integrations)). A key is shown **once**
(create, rotate); only its SHA-256 is stored.

```json
// Integration
{
  "id": "uuid", "name": "Bots", "domains": ["example.com"], "create_users": true,
  "created_at": "…", "last_used_at": "…" | null, "revoked_at": null, "device_count": 3
}
```

`domains: []` means the enabled SSO providers' domains.

### `GET /admin/api/integrations`

`[Integration, …]`, newest first. A plain array, not the pagination envelope.

### `POST /admin/api/integrations`

`{"name": "Bots", "domains": ["example.com"], "create_users": true}`: `domains` is optional
(default `[]`) and `create_users` defaults to `true`. `201`:

```json
{ "integration": { …Integration }, "key": "cai_…" }
```

### `POST /admin/api/integrations/{id}/rotate`

`200 {"key": "cai_…"}`. The old key stops working at once. Unknown → `404`; revoked → `400`.

### `DELETE /admin/api/integrations/{id}`

Revokes the integration (idempotent) and signs out every agent device it paired: their
sessions are deleted and their gate keys revoked. `200` with the Integration (`revoked_at`
set); unknown → `404`.

### `GET /admin/api/integrations/{id}/devices`

`[{"user_email", "device_id", "name", "last_seen_at"}]`, most recently seen first. Unknown
integration → `404`.

---

## Intelligence (AI keys)

Cloud-wide keys every signed-in Copper receives from `GET /v1/intelligence` (see
[api.md](api.md#intelligence-keys-)): a **Jev** (TypeSafe) key with its endpoint and model, and
an **LLM router** (LiteLLM) key with its base URL. Keys are encrypted at rest under the master
key and are **write-only** here: responses carry only their last four characters.

The same object carries the org-wide **agent round budget** (`agent.max_turns`): how many rounds
of tool calls Copper's agent pane may run for one question, for everyone on the instance. It is
not a key — it is plaintext, and `GET /v1/intelligence` serves it whether or not keys are shared.

Settings object (`GET`, `PUT` and `DELETE` responses):

```json
{
  "enabled": true,
  "jev": { "key_last4": "x7Qa", "endpoint": "https://api.typesafe.ai/v1/systemone", "model": "jev-latest" },
  "jev_override": {
    "key_last4": "OvKy", "endpoint": "https://staged.example.com/v1/systemone", "model": "jev-latest",
    "emails": ["ana@example.com"], "min_version": "1.0.20261209.138"
  },
  "router": { "key_last4": "9fZk", "url": "https://llm.example.com" },
  "telemetry": { "endpoint": "https://collector.example.com/v1/telemetry", "key_last4": "TeLk" },
  "agent": { "max_turns": 100 },
  "updated_at": "2026-10-05T20:45:00Z",
  "updated_by": "admin@cloud.example.com",
  "defaults": {
    "jev_endpoint": "https://api.typesafe.ai/v1/systemone",
    "jev_model": "jev-latest",
    "agent_max_turns": 60
  }
}
```

* `jev` / `jev_override` / `router` / `telemetry`: `null` when not set. `key_last4` is `""`
  for keys shorter than 12 characters (nothing is revealed); `telemetry.key_last4` is `null`
  when the collector has no key.
* `jev_override` (0.14.0+): the staged Jev, served instead of `jev` to the listed `emails`
  (lowercase; empty = every account) whose Copper is at least `min_version` (`null` = any
  version), with `jev` attached as their fallback. It always has emails or a `min_version`.
* `telemetry` (0.14.0+): the Agent Telemetry collector handed to Coppers. Coppers send no
  remote telemetry while it is `null`.
* `enabled`: sharing toggle. `false` keeps the keys but `GET /v1/intelligence` answers with
  nulls. Defaults to `true`.
* `agent`: `{"max_turns": N}` with N in 1–500, or `null` when the org sets no budget (each
  Copper then uses its own setting). `defaults.agent_max_turns` is Copper's own default (60),
  shown as a hint.
* `defaults` has no router URL: there is no built-in gateway (0.8.1+; older servers sent a
  `router_url` hint).
* `updated_by`: admin email, or `"cli"` for `copper-cloud intelligence …`; `null` when unset.

### `GET /admin/api/intelligence`

The settings object.

### `PUT /admin/api/intelligence`

```json
// request — every field optional
{
  "jev": { "key": "…", "endpoint": "https://…", "model": "jev-latest" },
  "jev_override": { "key": "…", "endpoint": "https://…", "model": "…", "emails": ["…"], "min_version": "1.0.20261209.138" },
  "router": { "key": "…", "url": "https://…" },
  "telemetry": { "endpoint": "https://…", "key": "…" },
  "agent": { "max_turns": 100 },
  "enabled": true
}
// 200 → settings object
```

* A missing block is left unchanged; `null` (e.g. `"jev": null`) removes that block.
* Inside a block every field is optional: a missing (or empty) `endpoint` / `model` / `url`
  keeps the stored value, or takes the default for a new block; a missing `key` keeps the
  stored key (required when the block is new). The router has **no default URL**: a new
  `router` block needs both `key` and `url` (`400` otherwise); afterwards the stored URL is
  kept until a new one is given. So `{"router": {"url": "https://…"}}` moves
  the gateway without re-entering the key.
* Keys: 8–4096 printable ASCII characters, no spaces (surrounding whitespace is trimmed).
  URLs: `http://` or `https://` with a host, ≤ 2048 characters; a trailing `/` is dropped.
  Model: 1–200 characters. Unknown fields → `400`.
* `jev_override` follows the `jev` rules, plus `emails` (≤ 500, trimmed, lowercased, `[]`
  clears the list) and `min_version` (dot-separated numbers, `""` clears it); a missing field
  keeps the stored value. The result must have emails or a `min_version` (`"0"` stages it for
  every Copper): an override with neither is `400`, so a staged endpoint never silently
  replaces Jev for everyone. It also needs a stored primary `jev` to fall back to: storing an
  override without one, or removing `jev` while an override is stored, is `400`.
* `telemetry`: a new block needs `endpoint`; `key` is optional (`""` removes the stored key,
  missing keeps it).
* `agent` follows the same rules: missing = unchanged, `null` = clear (Coppers fall back to
  their own setting), `{"max_turns": N}` = set. N must be an integer from 1 to 500; anything
  else (0, 501, `1.5`, `"100"`, a missing `max_turns`, extra fields) → `400` and nothing is
  stored. Changes are audited as `intelligence.update` with `agent` in the detail.

### `DELETE /admin/api/intelligence`

Removes every key block (`jev`, `jev_override`, `router`, `telemetry`) and resets `enabled` to `true`. The agent budget is not a key and stays
(clear it with `PUT {"agent": null}`). `200` → the settings object.

---

## Access keys

An access key is a per-person gate credential: `ck_` + 43 base64url chars (32 random bytes).
Only its SHA-256 is stored; the plaintext is returned **once**, by `POST`.

Key object (`GET` items and the `POST` response):

```json
{
  "id": "0192f1c9-…",
  "label": "Ana's MacBook",
  "email": "ana@example.com",
  "created_at": "2026-10-01T18:10:00Z",
  "created_by": "admin@cloud.example.com",
  "expires_at": "2026-10-31T18:10:00Z",
  "revoked_at": null,
  "last_used_at": "2026-10-02T09:00:00Z",
  "uses": 1,
  "max_uses": 1,
  "status": "active"
}
```

* `email`: when set, signup with this key must use this email (case-insensitive).
* `created_by`: admin email; `null` for keys minted by pairing (label `"<device> via
  pairing"`) or whose admin was deleted.
* `uses`: number of sign-ins (signup / login) performed through the key. When `max_uses` is
  set and `uses >= max_uses`, the key can no longer **sign anyone in** (status `exhausted`),
  but Coppers already signed in with it keep working. So `max_uses: 1` = a one-person
  invite.
* `status`: `"active" | "revoked" | "expired" | "exhausted"` (first that applies:
  revoked, then expired, then exhausted).
* `last_used_at`: last gated request with this key (updated at most once a minute).

### `GET /admin/api/access-keys?limit=&offset=&status=`

`status` (optional) filters to one status. Response: pagination envelope of key objects.

### `POST /admin/api/access-keys`

```json
// request
{ "label": "Ana's MacBook", "email": "ana@example.com", "expires_in_days": 30, "max_uses": 1 }
// 201
{
  "id": "0192f1c9-…",
  "label": "Ana's MacBook",
  "email": "ana@example.com",
  "created_at": "…",
  "created_by": "admin@cloud.example.com",
  "expires_at": "…",
  "revoked_at": null,
  "last_used_at": null,
  "uses": 0,
  "max_uses": 1,
  "status": "active",
  "key": "ck_4fJ9…(43 chars)",
  "link_code": "copper-cloud://cloud.example.com:443/#k=ck_4fJ9…&fp=9f86…"
}
```

* `label` required, 1–200 chars. `email` optional (validated). `expires_in_days` optional,
  1–3650 (omit/null = never). `max_uses` optional, 1–1000000 (omit/null = unlimited).
* `key` and `link_code` are returned **only here, once**. The portal shows them in a "shown
  once" dialog with copy buttons. The person pastes the `link_code` into Copper
  (Settings › Cloud › Connect).

### `DELETE /admin/api/access-keys/{id}` — revoke

`200` → the key object with `revoked_at` set / `status: "revoked"`. Takes effect on the next
request (no cache). Revoking an already-revoked key is a no-op `200`. Unknown id → `404`.

---

## People (users)

User object:

```json
{
  "id": "0192f1d0-…",
  "email": "ana@example.com",
  "display_name": "Ana",
  "created_at": "2026-10-01T18:20:00Z",
  "last_seen_at": "2026-10-02T09:00:00Z",
  "disabled": false,
  "device_count": 2,
  "canvas_count": 3
}
```

`last_seen_at` = latest device activity (`null` if never). `canvas_count` = canvases the user
is a member of on the linked Canvas Cloud (including their Personal canvas, which is created
the first time their Copper lists canvases), read from `GET /v1/apps/self/users` and cached
30 s; `null` when no Canvas Cloud is linked or it does not answer. There is no "create user" call: people sign up from Copper with the access
key you gave them (directory mode) or the instance link code (open mode).

### `GET /admin/api/users?limit=&offset=&q=`

`q` (optional): case-insensitive substring of email or display name. Pagination envelope.

### `PATCH /admin/api/users/{id}`

```json
// request (either optional)
{ "disabled": true, "display_name": "Ana P." }
// 200 → user object
```

Disabling revokes all of the user's sessions immediately, disconnects their live canvas
peers (queued to the linked Canvas Cloud: `disconnect_user`, plus `upsert_user` with
`disabled: true` — [provisioning](canvas-link.md#user-provisioning)) and blocks sign-in (`401 account_disabled` in Copper). Their phones' [device agent](api.md#device-agent-relay)
streams close with `revoked` and their agent calls in flight fail (0.13.1); their agent tokens
are refused until they are enabled again. `display_name` must not be empty.
Unknown id (or not a UUID) → `404`.

### `DELETE /admin/api/users/{id}`

Permanently deletes the user and everything they own: sessions, devices, sync docs, history,
pairing codes, access keys bound to their email, their legacy (pre-0.9) canvas rows and
legacy invites addressed to their email. On the linked Canvas Cloud (queued in the same
transaction, `delete_user`) their app user is deleted together with the canvases they own
(Personal and shared — including other members' access to them) and their memberships;
Canvas Cloud closes those rooms. Their device agent links and tokens go with the user; their
phones' agent streams close with `revoked` and calls in flight fail at once (0.13.1).

```json
{ "ok": true }
```

### `POST /admin/api/users/{id}/reset-password`

```json
// request
{ "password": "new password, 10+ chars" }
// 200 — all of the user's sessions are revoked
{ "ok": true, "revoked_sessions": 2 }
```

---

## Devices

Device ids are generated by each Copper install and are unique **per user** (one install
signed into two accounts appears twice, once per user).

Device object:

```json
{
  "id": "6b1e…",
  "user_id": "0192f1d0-…",
  "user_email": "ana@example.com",
  "name": "Ana's MacBook Pro",
  "created_at": "…",
  "last_seen_at": "…"
}
```

### `GET /admin/api/devices?limit=&offset=&user_id=`

`user_id` optional filter. Pagination envelope, newest (`created_at`) first.

### `DELETE /admin/api/devices/{id}?user_id=`

Removes the device: its sessions are revoked and its `tabs:<id>` sync doc deleted. **Pass
`user_id`** (from the device object) to remove exactly that row; without it, every account's
row for that device id is removed.

```json
{ "ok": true, "deleted": 1 }
```

---

## Canvases

Canvas object (content is never exposed):

```json
{
  "id": "0192f1d5-…",
  "name": "Roadmap",
  "kind": "shared",
  "owner_id": "0192f1d0-…",
  "owner_email": "ana@example.com",
  "member_count": 3,
  "share_link_count": 2,
  "created_at": "…",
  "updated_at": "…"
}
```

`kind`: `"personal" | "shared"`. `share_link_count` counts active (not revoked) canvas
share links; link tokens and canvas content are never exposed to the admin API.

Canvases live on the linked Canvas Cloud; these endpoints read and delete them there
(`/v1/apps/self/canvases`).

### `GET /admin/api/canvases?limit=&offset=&kind=`

`kind` optional filter (`personal` | `shared`, else `400`). Pagination envelope plus
`linked`:

```json
{ "items": [ /* canvas objects */ ], "total": 15, "limit": 100, "offset": 0, "linked": true }
```

No Canvas Cloud linked → `200` with `items: []`, `total: 0`, `linked: false`. Linked but
unreachable → `502 {"error":"canvas_upstream",…}`.

### `DELETE /admin/api/canvases/{id}`

Deletes the canvas on Canvas Cloud, with its history, members and invites; connected peers
are disconnected (`4404`). A deleted Personal canvas is recreated empty the next time its
owner opens it. Unknown id → `404`; no link → `503 canvas_unavailable`; unreachable →
`502 canvas_upstream`.

```json
{ "ok": true }
```

---

## Canvas Cloud link

The linked Canvas Cloud that serves canvases ([canvas-link.md](canvas-link.md#admin-api) has
the full reference with examples).

### `GET /admin/api/canvas-link`

```json
{
  "linked": true,
  "url": "http://127.0.0.1:8480",
  "enabled": true,
  "tls_fingerprint": null,
  "linked_at": "2026-10-19T18:02:11Z",
  "updated_at": "2026-10-19T18:02:11Z",
  "updated_by": "cli",
  "status": { "reachable": true, "version": "0.1.0", "error": null, "checked_at": "2026-10-19T18:30:00Z" },
  "bridge": { "connected": true, "last_event_at": "2026-10-19T18:29:41Z", "last_error": null },
  "migrations": { "migrated": 36, "failed": 0, "legacy_canvases": 36 }
}
```

Re-probes when the last check is older than 15 s. Not linked: `linked: false`, `enabled:
false`, the other fields `null`, `bridge.connected: false`. The app key is never returned.

### `PUT /admin/api/canvas-link`

```json
// request
{ "url": "https://canvas.example.com", "app_key": "cva_…", "tls_fingerprint": null }
// 200 → the GET body
```

Probes `GET /v1/info` and `GET /v1/apps/self/stats` with the key first; nothing is stored if
the input is invalid or the probe fails (`400 bad_request` with the reason). Users are
provisioned in the background.

### `DELETE /admin/api/canvas-link`

`{ "ok": true }`. Canvas routes answer `503 canvas_unavailable` from then on; nothing on
Canvas Cloud is deleted.

### `POST /admin/api/canvas-link/test`

```json
{ "ok": true, "version": "0.1.0", "latency_ms": 4, "error": null }
```

Always `200`; `ok: false` with `error` when not linked or unreachable.

---

## Pairing codes

Single-use codes a signed-in Copper mints (`POST /v1/auth/pairing`) to link and sign in
another Mac. Valid 10 minutes. Admins can see and revoke the active ones.

Pairing-code object:

```json
{
  "id": "0192f1e0-…",
  "user_id": "0192f1d0-…",
  "user_email": "ana@example.com",
  "device_name": "Ana's Mac mini",
  "created_by_device": "6b1e…",
  "created_at": "…",
  "expires_at": "…"
}
```

### `GET /admin/api/pairing-codes?limit=&offset=&user_id=`

Active (unused, unexpired) codes only. Pagination envelope.

### `DELETE /admin/api/pairing-codes/{id}`

Revokes an unused code. `{ "ok": true }`; unknown/used → `404`.

---

## Addons

Web bundles that replace a slot of the Copper window (concepts, manifest, bundle format,
resolution: [addons.md](addons.md)). An addon is identified by its manifest `id` (e.g.
`com.example.notes-sidebar`); an id that is not a valid addon id is a 404. Every change bumps
the addon's `revision`, writes an `addon.*` audit row and sends the SSE `addons` event to
every connected Copper. **Not paginated:** `GET addons` returns a plain array (an instance
has a handful of addons).

### `GET /admin/api/addons/slots`

```json
[{ "id": "agent-sidebar", "name": "Agent sidebar",
   "description": "The pane on the right of the page, toggled by ⌘E (Mac) or Ctrl+E (Linux, Windows). Replaces the built-in agent pane." }]
```

### `GET /admin/api/addons`

Every addon, by slot, then in resolution order (highest `priority`, then most recently
changed): an array of addon rows.

```json
[
  {
    "id": "com.example.notes-sidebar",
    "slot": "agent-sidebar",
    "name": "Notes sidebar",
    "enabled": true,
    "audience": "people",
    "people": [
      { "id": "0192f1c4-…", "email": "ana@example.com", "name": "Ana" },
      { "id": null, "email": "new.hire@example.com", "name": null }
    ],
    "settings": { "apiUrl": "https://api.example.com" },
    "priority": 0,
    "revision": 4,
    "current": { "version": "1.1.0", "sha256": "<hex>", "size": 48213,
                 "uploaded_at": "2026-10-19T18:04:05Z", "uploaded_by": "admin@example.com",
                 "current": true },
    "versions": [
      { "version": "1.1.0", "sha256": "<hex>", "size": 48213, "uploaded_at": "…", "uploaded_by": "admin@example.com", "current": true },
      { "version": "1.0.0", "sha256": "<hex>", "size": 47990, "uploaded_at": "…", "uploaded_by": null, "current": false }
    ],
    "manifest": { "schema": "copper-addon/1", "id": "com.example.notes-sidebar", "…": "…" },
    "created_at": "2026-10-19T17:00:00Z",
    "updated_at": "2026-10-19T18:04:05Z",
    "updated_by": "admin@example.com"
  }
]
```

- `people`: the audience emails (lower-cased), each with the user's `id` and display `name`
  once someone with that email has an account (`null` before). Kept when `audience` is
  `everyone`, but only used for `people`.
- `settings`: the admin's values only; the manifest's `settings[*].default` fill the rest when
  served. Build the settings form from `manifest.settings`.
- `versions`: newest first; `size` = served bundle bytes; `uploaded_by` = admin email, `null`
  for the server CLI or a deleted admin. `manifest` is the current version's.
- `updated_by`: admin email or `"cli"`.

### `GET /admin/api/addons/{id}`

One addon row (same shape). 404 if unknown.

### `POST /admin/api/addons?slot=<slot>` — upload

Body: the `.copperaddon` zip itself (not JSON, not multipart), `Content-Type:
application/zip` (`application/x-zip-compressed` and `application/octet-stream` are accepted
too; anything else → `415 unsupported_media_type`). At most `limits.max_addon_bytes`
(default 16 MiB) → `413`. `?slot=` is required and must equal the manifest's `slot` (the slot
the admin picked) → else `400`.

```ts
await fetch(`/admin/api/addons?slot=${slot}`, {
  method: 'POST', credentials: 'same-origin', body: file,
  headers: { 'X-Requested-With': 'copper-cloud-portal', 'Content-Type': 'application/zip' },
});
```

Answers the addon row plus `"upload"`:

| Status | `upload` | |
|---|---|---|
| 201 | `"created"` | new id: stored **off**, audience `people` with nobody |
| 200 | `"new_version"` | new version of an existing addon, now current |
| 200 | `"unchanged"` | that version is already stored with the same bytes |
| 409 | — | `{"error":"version_exists","message","id","version","sha256"}`: same version, other bytes (bump `version`) |
| 400 | — | `bad_request` with a message naming the problem: `manifest.json: …` (schema, id, version, slot, entry, permissions, settings, platforms) or `bundle: …` (not a zip, no manifest, unsafe path, symlink, missing entry, too many files, too large unzipped, zip bomb) |

### `PATCH /admin/api/addons/{id}`

Any subset (unknown fields → 400; an empty body → 400):

```json
{
  "enabled": true,
  "audience": "people",
  "people": ["ana@example.com", "new.hire@example.com"],
  "settings": { "apiUrl": "https://api.example.com", "pageSize": null },
  "priority": 10,
  "current_version": "1.0.0"
}
```

- `audience`: `"everyone"` | `"people"`. `people` **replaces** the list (emails, validated,
  lower-cased, de-duplicated, ≤ 5000); people without an account yet get the addon when they
  sign up with that email.
- `settings` **replaces** the admin's values: keys must be declared in the (new) current
  version's manifest and values must have the declared `type` (else 400); `null` drops a key
  (back to its default). ≤ 16 KiB.
- `priority`: −1000…1000 (higher wins within a slot).
- `current_version`: make a stored version current (roll back / forward); unknown → 400.

Answers the updated addon row.

### `DELETE /admin/api/addons/{id}`

Deletes the addon, every version and its audience → `{"ok": true}`. 404 if unknown. Coppers
remove it at their next check.

### `GET /admin/api/addons/{id}/versions/{version}/bundle`

The stored served bundle (`application/json`, `copper-addon-bundle/1`) for inspection. 404
if unknown.

---

## Audit log

### `GET /admin/api/audit?limit=&offset=`

```json
{
  "items": [
    {
      "id": 118,
      "admin_id": "0192f1c4-…",
      "admin_email": "admin@cloud.example.com",
      "action": "access_key.create",
      "target": "0192f1c9-…",
      "detail": { "label": "Ana's MacBook" },
      "at": "2026-10-01T18:10:00Z"
    }
  ],
  "total": 118, "limit": 20, "offset": 0
}
```

`id` is a number (sequence). `admin_email` is `null` if that admin was deleted. `detail` is an
object or `null`. Actions:

| `action` | `target` | `detail` |
|---|---|---|
| `login` / `logout` | admin id | `null` |
| `password.change` | admin id | `null` |
| `settings.update` | `"settings"` | the changed fields, e.g. `{"access_mode":"open"}` |
| `access_key.create` | key id | `{label, email}` |
| `access_key.revoke` | key id | `{label}` |
| `user.update` | user id | the changed fields + `{email}` (+ `revoked_sessions` when disabling) |
| `user.delete` | user id | `{email}` |
| `user.reset_password` | user id | `{email}` |
| `device.delete` | device id | `{user_id}` (or `{user_ids:[…]}` when deleted without `?user_id=`) |
| `canvas.delete` | canvas id | `{name}` |
| `pairing_code.revoke` | code id | `{user_id}` |
| `intelligence.update` | `"intelligence"` | changed blocks as `{key_changed, key_last4, endpoint, model}` (`jev`; `jev_override` adds `emails`, `min_version`) / `{key_changed, key_last4, url}` (`router`) / `{endpoint, key_changed, key_last4}` (`telemetry`) / `{max_turns}` (`agent`), or `null` when removed, `enabled`, and `via` (`"admin_api"` / `"cli"`) |
| `intelligence.clear` | `"intelligence"` | `{via}` |
| `intelligence.read` | user id | `{email, device_id, jev, jev_override, router, client_version}` (booleans: which blocks were served; `client_version` from `User-Agent`, or `null`) |
| `sso.provider.put` | provider id | `{kind, name, client_id, issuer, domains, auto_create, enabled, secret_changed, via}` |
| `sso.provider.delete` / `.enable` / `.disable` | provider id (`"*"` = all) | `{via}` (+ `providers` count) |
| `sso.password_signin` | `"settings"` | `{password_signin, via}` |
| `sso.user_create` / `sso.link` | user id | `{provider, email}`: an account created / linked by a first SSO sign-in (`admin_id: null`) |
| `integration.create` / `.rotate` / `.revoke` | integration id | `{name, domains, create_users, via}` / `{name, via}` / `{name, revoked_sessions, revoked_gate_keys, via}` |
| `agent.pair` | device id | `{integration_id, integration, user_id, email, device_name, created_user, revoked_sessions, revoked_gate_keys}` (`admin_id: null`) |
| `addon.create` | addon id | `{slot, name, version, sha256, size, files, via}` (first upload of an id) |
| `addon.upload` | addon id | same as `addon.create` (a new version, now current) |
| `addon.update` | addon id | the changed fields: `enabled`, `audience`, `priority`, `current_version`, `settings` (the keys only, never values), `people` (count) + `emails` (when ≤ 50); and `via` |
| `addon.delete` | addon id | `{slot, name, versions, via}` |

`intelligence.*`, `sso.*` and `integration.*` rows written by the server CLI, and rows written by
a user's read, an SSO sign-in or an agent pairing, have `admin_id: null` (`detail.via = "cli"`
for the CLI). Reads are recorded at most once per user per hour. No
audit row ever contains key material.

---

## Non-JSON responses to expect

* `405` with an empty body for a known route with the wrong method (e.g. `PUT settings`).
* Everything else is JSON, including 404s for unknown `/admin/api/...` paths.

## Hosting notes for the portal build

* Served from `/` by the binary: exact file → `<path>.html` → `<path>/index.html` → SPA
  fallback `index.html`. So `/keys` serves `keys.html` (Next `output: 'export'` default) or
  `keys/index.html` (`trailingSlash: true`) — both work.
* `/_next/static/*` is served `Cache-Control: public, max-age=31536000, immutable`; HTML is
  `no-store`.
* CSP: `default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline';
  script-src 'self' <hashes>; connect-src 'self'; frame-ancestors 'none'`. Next's static
  export emits inline bootstrap `<script>` tags (`self.__next_f.push(…)`); the server
  computes the SHA-256 of every inline `<script>` in each embedded HTML file and adds them
  as `'sha256-…'` sources to that file's `script-src`, so the export works unmodified. Do
  not generate inline scripts at runtime (`eval`, `new Function`, injected `<script>`), and
  do not load anything from other origins (fonts, CDNs) — bundle everything.
  Also sent: `X-Content-Type-Options: nosniff`, `Referrer-Policy: same-origin`.
* Paths owned by the server and never served from the portal: `/v1/*`, `/admin/api/*`,
  `/healthz`, `/metrics`, `/start` (SSO onboarding page), `/join/*` (canvas links).
* Dev: `next dev` proxies `/admin/api` to `https://127.0.0.1:8443`. With `tls.mode = "off"`
  locally the cookie has no `Secure` flag so plain-HTTP dev works.
