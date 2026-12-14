import ael
import ael.impl
import ael.ref
import packs.security as security

# Copper Cloud: one Rust daemon + one Postgres (README.md, docs/architecture.md).
# Containers follow the Cargo workspace (Cargo.toml) and the portal/ static export.
# Rust cross-crate imports (copper_cloud_core::…) are resolved by Cargo, not by AEL, so the
# crate-level `forbids` below are enforced on spec edges and by Cargo.toml; intra-crate
# module edges in crates/core and crates/copper-cloud are checked against live imports.

# ---------------------------------------------------------------------------------------------
# Containers

ael.Component("core") {
    title = "Copper Cloud core"
    statement = "Library crate copper-cloud-core: config, db, crypto, identity, sync, intelligence, device agent relay, addons and the /v1 router."
    runtime = "in_process_rust_crate"
    forbids = [
        ael.Forbid(ref.component("server")) { reason = "crates/core/Cargo.toml has no workspace deps: core is the stable base every other crate builds on; it never reaches the binary, admin API or CLI." }
        ael.Forbid(ref.component("canvas_link")) { reason = "canvas-link depends on core (Cargo.toml); the reverse edge would be a crate cycle." }
        ael.Forbid(ref.component("canvas_migrate")) { reason = "canvas-migrate depends on core (Cargo.toml); the reverse edge would be a crate cycle." }
        ael.Forbid(ref.component("portal")) { reason = "The portal is a static export that only talks to /admin/api over HTTP." }
    ]
}

ael.Component("server") {
    title = "copper-cloud binary"
    statement = "Binary + lib crate: CLI, serve bootstrap, doctor, admin CLI, the /admin/api admin API, the embedded portal and the /start page."
    runtime = "rust_binary"
}

ael.Component("portal") {
    title = "Admin portal"
    statement = "Next.js static export (portal/out) embedded into the release binary; talks only to /admin/api."
    runtime = "browser_static_export"
}

# --- core children ---------------------------------------------------------------------------

ael.Component("platform") {
    parent = ref.component("core")
    title = "Core platform"
    statement = "Config, db pool + embedded migrator, ApiError, ids/token helpers, bounded body extractors, shutdown signal, per-user event fan-out and observability."
    uses = [ael.Use(ref.component("core_app")) { purpose = "observe::track and record_pool_gauges take SharedState but only read db, started_at and cfg.trust_proxy (the only platform -> core_app edge; it closes the core import cycle)." }]
}

ael.Component("crypto") {
    parent = ref.component("core")
    title = "Envelope crypto"
    statement = "master_key -> HKDF-SHA256 KEK; per-user 32-byte data keys wrapped by the KEK; AES-256-GCM seal/open with caller-supplied AAD."
    implements = [ref.interface("sealed_blob_format")]
    uses = [ael.Use(ref.component("platform")) { purpose = "ApiError for open failures and ids::random_bytes for keys and nonces." }]
    forbids = [
        ael.Forbid(ref.component("identity")) { per = [ref.decision("server_side_envelope_encryption")] }
        ael.Forbid(ref.component("sync")) { per = [ref.decision("server_side_envelope_encryption")] }
        ael.Forbid(ref.component("intelligence")) { per = [ref.decision("server_side_envelope_encryption")] }
        ael.Forbid(ref.component("device_agent")) { per = [ref.decision("server_side_envelope_encryption")] }
        ael.Forbid(ref.component("addons")) { per = [ref.decision("server_side_envelope_encryption")] }
        ael.Forbid(ref.component("core_app")) { per = [ref.decision("server_side_envelope_encryption")] }
    ]
    preserves = [ref.invariant("aad_binds_owner_and_domain")]
}

ael.Component("transport") {
    parent = ref.component("core")
    title = "TLS and link codes"
    statement = "self-signed / ACME / hybrid TLS listener, leaf fingerprint for pinning, and copper-cloud:// link codes."
    uses = [ael.Use(ref.component("platform")) { purpose = "Config (tls section, public_url) and errors." }]
}

ael.Component("identity") {
    parent = ref.component("core")
    title = "Identity and access"
    statement = "Access mode + access keys, users/sessions/devices (Argon2id), pairing codes, single sign-on (Google/OIDC) and agent integrations."
    uses = [
        ael.Use(ref.component("platform")) { purpose = "Config, errors, token ids/sha256 and bounded JSON bodies." }
        ael.Use(ref.component("core_app")) { purpose = "Handlers take SharedState." }
        ael.Use(ref.component("crypto")) { purpose = "Wraps each new user's data key; seals SSO client secrets." }
        ael.Use(ref.component("transport")) { purpose = "Pairing and SSO responses carry link codes / onboarding links." }
        ael.Use(ref.component("sync")) { purpose = "Device delete removes the device's tabs:<id> doc (sync::tabs_domain)." }
        ael.Use(ref.component("device_agent")) { purpose = "Device delete revokes the device's agent link and tokens (device_agent::revoke_device)." }
    ]
    forbids = [ael.Forbid(ref.component("intelligence")) { reason = "Identity is the trust root; it must not depend on the most-edited feature module. Today sso.rs/agents.rs borrow intelligence::Actor and clean_url (waived in changes/identity-off-intelligence.k)." }]
    implements = [ref.interface("v1_http")]
    preserves = [ref.invariant("credentials_stored_as_sha256"), ref.invariant("login_failures_indistinguishable")]
}

ael.Component("sync") {
    parent = ref.component("core")
    title = "Sync"
    statement = "Sealed sync docs (whole-doc LWW with optimistic version check, last 20 revisions), append-only sealed history, metadata-only history deletes and the SSE event stream."
    implements = [ref.interface("v1_http")]
    consumes = [ref.interface("sealed_blob_format")]
    uses = [
        ael.Use(ref.component("platform")) { purpose = "Limits, errors, ids, bounded bodies, shutdown and the Events fan-out." }
        ael.Use(ref.component("core_app")) { purpose = "Handlers take SharedState." }
        ael.Use(ref.component("crypto")) { purpose = "Seals/opens doc and history payloads under the per-user data key." }
        ael.Use(ref.component("identity")) { purpose = "AuthUser / KeyedUser extractors (session + unwrapped data key)." }
    ]
    preserves = [ref.invariant("user_scoped_data"), ref.invariant("aad_binds_owner_and_domain")]
}

ael.Component("intelligence") {
    parent = ref.component("core")
    title = "Cloud-wide intelligence keys"
    statement = "Sealed Jev + LLM router keys, staged Jev override with primary fallback, telemetry collector and the org agent round budget, served by GET /v1/intelligence."
    implements = [ref.interface("v1_http")]
    consumes = [ref.interface("sealed_blob_format")]
    uses = [
        ael.Use(ref.component("platform")) { purpose = "Errors." }
        ael.Use(ref.component("core_app")) { purpose = "Handler takes SharedState." }
        ael.Use(ref.component("crypto")) { purpose = "Settings data key wrapped by the KEK; keys sealed with intelligence:* AAD." }
        ael.Use(ref.component("identity")) { purpose = "GET /v1/intelligence requires an AuthUser session." }
    ]
}

ael.Component("device_agent") {
    parent = ref.component("core")
    title = "Device agent relay"
    statement = "Device links, frames mailbox, cat_ agent tokens, the MCP endpoint at /v1/agent/mcp and the in-memory Hub of streams and in-flight calls."
    implements = [ref.interface("agent_mcp"), ref.interface("v1_http")]
    uses = [
        ael.Use(ref.component("platform")) { purpose = "DeviceAgentTuning config, errors, ids, bounded bodies and shutdown." }
        ael.Use(ref.component("core_app")) { purpose = "Hub lives on AppState; handlers take SharedState." }
        ael.Use(ref.component("identity")) { purpose = "Phone-side routes authenticate with AuthUser." }
        ael.Use(ref.component("sync")) { purpose = "Frames streams reuse sync::session_alive and SSE_REVALIDATE to end when the session dies." }
        ael.Use(ref.component("transport")) { purpose = "mcp_url builds the public URL with link::LinkCode." }
    ]
}

ael.Component("addons") {
    parent = ref.component("core")
    title = "Addons"
    statement = "Typed slot overrides: .copperaddon zip bundles (Deflate/Stored only), manifest validation, storage and per-user resolution."
    uses = [
        ael.Use(ref.component("platform")) { purpose = "Errors, ids and events." }
        ael.Use(ref.component("core_app")) { purpose = "Routes take SharedState." }
        ael.Use(ref.component("identity")) { purpose = "Routes authenticate with AuthUser; store resolves people by email." }
    ]
}

ael.Component("core_app") {
    parent = ref.component("core")
    title = "Core app composition and instance gate"
    statement = "AppState, the /v1 router composition, the instance gate (instance key / access key -> GateIdentity) and the per-IP auth rate limiter."
    implements = [ref.interface("v1_http")]
    uses = [
        ael.Use(ref.component("platform")) { purpose = "Config, errors, ids, observe::track layer." }
        ael.Use(ref.component("crypto")) { purpose = "AppState holds the Crypto KEK." }
        ael.Use(ref.component("identity")) { purpose = "Gate looks up access keys and the cached access mode; merges auth/pairing/sso/agents routes." }
        ael.Use(ref.component("sync")) { purpose = "Merges sync routes." }
        ael.Use(ref.component("intelligence")) { purpose = "Merges the intelligence route." }
        ael.Use(ref.component("device_agent")) { purpose = "Merges relay routes, exempts /v1/agent/* from the gate, starts the user sweep." }
        ael.Use(ref.component("addons")) { purpose = "Merges addon routes." }
    ]
    preserves = [ref.invariant("gate_before_v1")]
}

# --- server children -------------------------------------------------------------------------

ael.Component("admin_api") {
    parent = ref.component("server")
    title = "Admin API"
    statement = "/admin/api/*: cc_admin cookie sessions, CSRF header, audited admin mutations over people, keys, SSO, integrations, intelligence, addons and the canvas link."
    implements = [ref.interface("admin_http")]
    uses = [
        ael.Use(ref.component("core_app")) { purpose = "Handlers take SharedState / AppState." }
        ael.Use(ref.component("platform")) { purpose = "Errors, bounded bodies/query params, ids." }
        ael.Use(ref.component("identity")) { purpose = "access keys + mode, auth helpers, SSO providers, agent integrations." }
        ael.Use(ref.component("intelligence")) { purpose = "intelligence::apply / clear / masked_view behind PUT/DELETE /admin/api/intelligence." }
        ael.Use(ref.component("device_agent")) { purpose = "revoke_user on disable/delete, revoke_device on device delete." }
        ael.Use(ref.component("sync")) { purpose = "sync::tabs_domain in the admin device-delete cascade." }
        ael.Use(ref.component("transport")) { purpose = "Leaf fingerprint and link codes in the overview and new access keys." }
        ael.Use(ref.component("canvas_link")) { purpose = "Link admin (put/test/delete) and user provisioning hooks on disable/delete." }
        ael.Use(ref.component("web_shell")) { purpose = "crate::version() in the overview." }
    ]
    preserves = [ref.invariant("admin_csrf_and_session"), ref.invariant("admin_surfaces_never_return_secrets")]
}

ael.Component("cli") {
    parent = ref.component("server")
    title = "CLI"
    statement = "clap commands: serve, migrate, doctor, link-code, tls-init, init-config, admin, intelligence, addons and canvas subcommands."
    uses = [
        ael.Use(ref.component("platform")) { purpose = "Config, db pool and migrator." }
        ael.Use(ref.component("core_app")) { purpose = "AppState for serve and admin commands." }
        ael.Use(ref.component("identity")) { purpose = "admin users/access-mode/sso/integration commands." }
        ael.Use(ref.component("intelligence")) { purpose = "copper-cloud intelligence set/show/clear go through apply/clear." }
        ael.Use(ref.component("sync")) { purpose = "admin history delete reuses sync::delete_history." }
        ael.Use(ref.component("transport")) { purpose = "tls-init, link-code, healthcheck pinning." }
        ael.Use(ref.component("canvas_link")) { purpose = "canvas link/unlink/status/sync-users." }
        ael.Use(ref.component("canvas_migrate")) { purpose = "canvas migrate." }
        ael.Use(ref.component("admin_api")) { purpose = "admin create-admin/reset-admin-password reuse admin_api's account helpers and audit." }
        ael.Use(ref.component("web_shell")) { purpose = "serve builds the app with build_app_with_link; doctor checks the embedded portal." }
    ]
}

ael.Component("web_shell") {
    parent = ref.component("server")
    title = "Web shell"
    statement = "build_app composition (core /v1 + canvas link + /admin/api), embedded portal with per-file CSP, /start onboarding page and the Canvas App at /canvas/."
    uses = [
        ael.Use(ref.component("core_app")) { purpose = "app_with composes the /v1 router behind the gate." }
        ael.Use(ref.component("identity")) { purpose = "/start page reads SSO providers and instance name." }
        ael.Use(ref.component("canvas_link")) { purpose = "Link router, landing router and info_layer." }
        ael.Use(ref.component("admin_api")) { purpose = "Nests admin_api::router at /admin/api." }
    ]
}

# --- canvas crates ---------------------------------------------------------------------------

ael.Component("canvas_link") {
    title = "Canvas link"
    statement = "Proxies the canvas API and WebSockets to a linked Canvas Cloud as the signed-in user, holds the sealed app key, bridges events and provisions users via an outbox."
    uses = [
        ael.Use(ref.component("identity")) { purpose = "The proxy authenticates Coppers with AuthUser before adding X-Canvas-User." }
        ael.Use(ref.component("core_app")) { purpose = "AppState." }
        ael.Use(ref.component("crypto")) { purpose = "Seals the app key (AAD canvas_link:app_key)." }
        ael.Use(ref.component("platform")) { purpose = "Events (canvas event bridge), errors, ids, shutdown." }
    ]
    forbids = [
        ael.Forbid(ref.component("server")) { reason = "copper-cloud depends on canvas-link (Cargo.toml); the binary composes it, never the reverse." }
        ael.Forbid(ref.component("canvas_migrate")) { reason = "Independent sibling crates: migrate is a one-shot CLI tool, the link is the live proxy." }
    ]
    preserves = [ref.invariant("canvas_app_key_never_exposed")]
}

ael.Component("canvas_migrate") {
    title = "Canvas migrate"
    statement = "copper-cloud canvas migrate: reads the legacy canvas tables, streams them to Canvas Cloud's import, verifies each by digest and records a ledger."
    uses = [
        ael.Use(ref.component("crypto")) { purpose = "Opens legacy sealed canvas rows." }
        ael.Use(ref.component("platform")) { purpose = "Db pool and ids." }
    ]
    forbids = [
        ael.Forbid(ref.component("canvas_link")) { reason = "crates/canvas-migrate/Cargo.toml: TLS is the caller's business, rustls + pinning live in canvas-link; run() takes a pre-configured client." }
        ael.Forbid(ref.component("server")) { reason = "copper-cloud depends on canvas-migrate (Cargo.toml)." }
    ]
}

# --- portal children -------------------------------------------------------------------------

ael.Component("portal_client") {
    parent = ref.component("portal")
    title = "Portal API client"
    statement = "Typed fetch client (CSRF header, login redirect), wire types for /admin/api and the NEXT_PUBLIC_MOCK in-memory mock."
    consumes = [ref.interface("admin_http")]
}

ael.Component("portal_ui") {
    parent = ref.component("portal")
    title = "Portal UI"
    statement = "Next.js pages, components and hooks of the admin console."
    uses = [ael.Use(ref.component("portal_client")) { purpose = "Every page reads and writes through lib/api.ts and lib/types.ts." }]
}

# ---------------------------------------------------------------------------------------------
# Trust boundaries (security pack)

ael.Interface("v1_http") {
    mechanism = "api"
    title = "Copper /v1 API"
    statement = "HTTPS + SSE API used by Copper clients: auth, devices, pairing, SSO, sync, intelligence, addons, device agent links and the proxied canvas API."
    compatibility = "Coppers in the field are not force-updated: changes are additive; new capabilities are advertised in GET /v1/info features."
    delivery = "Request/response; SSE events are best-effort with a resync event on lag."
}

ael.Interface("admin_http") {
    mechanism = "api"
    title = "Admin API /admin/api"
    statement = "JSON API of the admin portal; docs/admin-api.md is its contract and portal/src/lib/types.ts mirrors it."
    compatibility = "Ships in one binary with the embedded portal, so server and portal change in the same release; docs/admin-api.md, portal/src/lib/types.ts and portal/src/lib/mock.ts must change with admin_api.rs."
}

ael.Interface("agent_mcp") {
    mechanism = "wire"
    title = "Device agent MCP + frames"
    statement = "MCP JSON-RPC (JSON or SSE answers) at /v1/agent/mcp with cat_ tokens, relayed to the phone over the frames mailbox at /v1/me/links/{id}/frames."
    compatibility = "Protocol versions listed in mcp::PROTOCOL_VERSIONS; frames carry FRAMES_PROTOCOL; request ids are stable across stream re-attach."
    delivery = "At-least-once to the device (re-sent on re-attach, device dedupes by request id); exactly one final answer to the agent."
}

ael.Interface("sealed_blob_format") {
    mechanism = "format"
    title = "Sealed blob format"
    statement = "AES-256-GCM nonce(12) || ciphertext || tag, with AAD <user_id>:<domain> (history: <user_id>:history; settings: intelligence:*, canvas_link:app_key)."
    compatibility = "Permanent: every stored row depends on it. Changing nonce layout, KEK derivation info or any AAD string makes existing rows unreadable without a migration."
    preserves = [ref.invariant("aad_binds_owner_and_domain")]
}

security.Bind(ref.interface("v1_http")) { integrity = "untrusted" }
security.Bind(ref.interface("admin_http")) { integrity = "untrusted" }
security.Bind(ref.interface("agent_mcp")) { integrity = "untrusted" }
security.Bind(ref.component("crypto")) { privilege = "privileged" }
security.Bind(ref.component("admin_api")) { privilege = "privileged" }
security.Bind(ref.component("portal")) { privilege = "untrusted" }

# ---------------------------------------------------------------------------------------------
# Cross-cutting invariants

ael.Invariant("aad_binds_owner_and_domain") {
    category = "security"
    title = "AAD binds owner and domain"
    statement = "Every sealed blob is sealed with AAD naming its owner and domain, so a row copied to another user or domain fails to open instead of decrypting."
    scope = [ref.component("crypto"), ref.component("sync")]
}

ael.Invariant("user_scoped_data") {
    category = "security"
    title = "User-scoped data"
    statement = "Every query touching user data is filtered by the authenticated user_id; tabs:<device_id> docs are writable only by that device; history deletes refuse unknown parameters so a typo cannot widen a delete."
    scope = [ref.component("sync"), ref.component("identity")]
}

ael.Invariant("credentials_stored_as_sha256") {
    category = "security"
    title = "Bearer credentials stored only as SHA-256"
    statement = "Session tokens, access keys, pairing codes, agent integration keys, cat_ agent tokens and admin session cookies are stored only as SHA-256 digests; plaintext is returned once at creation."
    scope = [ref.component("identity"), ref.component("device_agent"), ref.component("admin_api")]
}

ael.Invariant("admin_surfaces_never_return_secrets") {
    category = "security"
    title = "Admin surfaces never return secrets"
    statement = "The admin API, portal and CLI show intelligence keys, SSO client secrets and the canvas app key only as their last four characters (or not at all)."
    scope = [ref.component("admin_api"), ref.component("intelligence"), ref.component("identity"), ref.component("canvas_link")]
}

ael.Invariant("canvas_app_key_never_exposed") {
    category = "security"
    title = "Canvas app key never exposed"
    statement = "The Canvas Cloud app key is sealed (AAD canvas_link:app_key), never returned by the admin API, never forwarded with Copper credentials, and a Canvas Cloud 401 becomes 502 canvas_upstream so it never signs Coppers out."
    scope = [ref.component("canvas_link")]
}

# ---------------------------------------------------------------------------------------------
# Decisions (docs/security.md, docs/architecture.md)

ael.Decision("server_side_envelope_encryption") {
    title = "Server-side envelope encryption at rest"
    statement = "master_key -> HKDF KEK -> per-user wrapped data keys -> AES-256-GCM blobs; the server decrypts to serve clients."
    rationale = "Threat model goal 3: a stolen database dump or snapshot without the master key reveals no synced content, while the server can still serve history pages and docs. Keeping crypto a leaf keeps the KEK code reviewable in one 200-line file."
    governs = [ref.component("crypto"), ref.component("sync"), ref.interface("sealed_blob_format")]
    rejected_alternatives = {
        end_to_end_encryption = "Out of scope for v1 (docs/security.md): the server must decrypt to serve clients."
        key_rotation = "Not in v1: master-key rotation is a documented manual procedure (README roadmap), so the KEK derivation and AAD strings are effectively permanent."
    }
}

ael.Decision("single_process_in_memory_fanout") {
    title = "Single process, in-memory fan-out"
    statement = "Sync events (Events) and device agent calls (Hub) live in process memory of one daemon per instance; nothing about calls is stored."
    rationale = "docs/architecture.md: single-process by design (one daemon per instance); keeps the relay and SSE free of a broker."
    governs = [ref.component("device_agent"), ref.component("sync")]
    rejected_alternatives = {
        multi_instance_ha = "Out of scope for v1 (docs/security.md); would need a shared broker for Events and Hub, and a CLI change already needs a 10 s sweep to reach the running process."
    }
}

ael.Decision("canvases_via_linked_canvas_cloud") {
    title = "Canvases served by a linked Canvas Cloud"
    statement = "Since 0.11.0 copper-cloud proxies the unchanged canvas API to a separate Canvas Cloud with one app key and X-Canvas-User; the in-process canvas engine was removed."
    rationale = "Coppers need no update (same API), and canvas storage, Yjs rooms and membership checks live in one dedicated service (docs/canvas-link.md)."
    governs = [ref.component("canvas_link"), ref.component("canvas_migrate")]
    rejected_alternatives = {
        in_process_yrs_engine = "crates/canvas (yrs) was removed in 0.11.0; its legacy tables are kept only so sqlx migrations still apply and are read only by canvas migrate."
    }
}

# ---------------------------------------------------------------------------------------------
# Ownership

impl.Bind(ref.component("platform")) {
    owns = [
        impl.glob("crates/core/src/config.rs"), impl.glob("crates/core/src/db.rs")
        impl.glob("crates/core/src/error.rs"), impl.glob("crates/core/src/ids.rs")
        impl.glob("crates/core/src/extract.rs"), impl.glob("crates/core/src/shutdown.rs")
        impl.glob("crates/core/src/events.rs"), impl.glob("crates/core/src/observe.rs")
        impl.glob("crates/core/build.rs")
    ]
}
impl.Bind(ref.component("crypto")) {
    owns = [impl.glob("crates/core/src/crypto.rs")]
    code = [impl.symbol("Crypto")]
}
impl.Bind(ref.component("transport")) {
    owns = [impl.glob("crates/core/src/tls.rs"), impl.glob("crates/core/src/link.rs")]
}
impl.Bind(ref.component("identity")) {
    owns = [
        impl.glob("crates/core/src/auth.rs"), impl.glob("crates/core/src/access.rs")
        impl.glob("crates/core/src/pairing.rs"), impl.glob("crates/core/src/sso.rs")
        impl.glob("crates/core/src/agents.rs")
    ]
}
impl.Bind(ref.component("sync")) {
    owns = [impl.glob("crates/core/src/sync.rs")]
}
impl.Bind(ref.component("intelligence")) {
    owns = [impl.glob("crates/core/src/intelligence.rs")]
}
impl.Bind(ref.component("device_agent")) {
    owns = [impl.glob("crates/core/src/device_agent/**")]
}
impl.Bind(ref.component("addons")) {
    owns = [impl.glob("crates/core/src/addons/**")]
}
impl.Bind(ref.component("core_app")) {
    owns = [impl.glob("crates/core/src/app.rs"), impl.glob("crates/core/src/state.rs"), impl.glob("crates/core/src/lib.rs")]
    code = [impl.symbol("AppState")]
}
impl.Bind(ref.component("admin_api")) {
    owns = [impl.glob("crates/copper-cloud/src/admin_api.rs"), impl.glob("crates/copper-cloud/src/admin_addons.rs")]
}
impl.Bind(ref.component("cli")) {
    owns = [
        impl.glob("crates/copper-cloud/src/cli.rs"), impl.glob("crates/copper-cloud/src/admin.rs")
        impl.glob("crates/copper-cloud/src/admin_addons_cli.rs"), impl.glob("crates/copper-cloud/src/doctor.rs")
        impl.glob("crates/copper-cloud/src/serve.rs"), impl.glob("crates/copper-cloud/src/main.rs")
        impl.glob("crates/copper-cloud/build.rs")
    ]
}
impl.Bind(ref.component("web_shell")) {
    owns = [
        impl.glob("crates/copper-cloud/src/lib.rs"), impl.glob("crates/copper-cloud/src/portal.rs")
        impl.glob("crates/copper-cloud/src/start.rs"), impl.glob("crates/copper-cloud/src/canvas_app.rs")
    ]
    code = [impl.symbol("build_app_with_link")]
}
impl.Bind(ref.component("canvas_link")) {
    owns = [impl.glob("crates/canvas-link/src/**")]
}
impl.Bind(ref.component("canvas_migrate")) {
    owns = [impl.glob("crates/canvas-migrate/src/**")]
}
impl.Bind(ref.component("portal_client")) {
    owns = [impl.glob("portal/src/lib/**")]
}
impl.Bind(ref.component("portal_ui")) {
    owns = [
        impl.glob("portal/src/app/**"), impl.glob("portal/src/components/**"), impl.glob("portal/src/hooks/**")
        impl.glob("portal/scripts/**"), impl.glob("portal/*.ts"), impl.glob("portal/*.mjs")
    ]
}

impl.Bind(ref.interface("admin_http")) {
    code = [impl.file("docs/admin-api.md"), impl.file("portal/src/lib/types.ts")]
}
impl.Bind(ref.interface("sealed_blob_format")) {
    code = [impl.symbol("seal_with"), impl.symbol("open_with")]
}

# Cross-cutting verifiers (tests in crates/*/tests are ignored for ownership but still resolve)
impl.Bind(ref.invariant("aad_binds_owner_and_domain")) {
    verified_by = [impl.symbol("tamper_detected"), impl.symbol("user_aad_format")]
}
impl.Bind(ref.invariant("user_scoped_data")) {
    verified_by = [
        impl.symbol("tabs_domain_ownership")
        impl.symbol("delete_all_leaves_other_users_alone")
        impl.symbol("delete_auth_and_bad_params")
    ]
}
impl.Bind(ref.invariant("credentials_stored_as_sha256")) {
    verified_by = [impl.symbol("signup_login_me_logout"), impl.symbol("agent_pairing_end_to_end")]
}
impl.Bind(ref.invariant("admin_surfaces_never_return_secrets")) {
    verified_by = [impl.symbol("masking"), impl.symbol("admin_sso_api_never_returns_the_secret"), impl.symbol("debug_redacts_key")]
}
impl.Bind(ref.invariant("canvas_app_key_never_exposed")) {
    verified_by = [impl.symbol("upstream_401_is_never_forwarded"), impl.symbol("admin_link_lifecycle")]
}
