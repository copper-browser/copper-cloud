import ael
import ael.impl
import ael.ref
import packs.security as security

# R3: gate, sessions, pairing, SSO (docs/security.md "Layers").

ael.Config(ref.component("identity"), "access_mode") {
    set_at = "dynamic"
    values = ["open", "directory"]
    default = "open"
    title = "Access mode"
    statement = "server_settings.access_mode: open accepts the shared instance key and access keys; directory accepts only per-person access keys. No row means open; fresh installs (install.sh / Terraform) write directory. Cached 5 s per process."
}

ael.Invariant("access_mode_fails_closed") {
    category = "security"
    title = "A corrupt access_mode fails closed"
    statement = "access::load_access_mode accepts only the JSON strings open or directory (no row = open); any other value is an error like an unreadable database, so a corrupted or hand-edited row never re-opens a directory-mode instance to the shared instance key."
    scope = [ref.component("identity")]
}

ael.Invariant("gate_before_v1") {
    category = "security"
    title = "Gate before /v1"
    statement = "Every /v1 request except POST /v1/auth/pair, the SSO routes, POST /v1/agents/pair and /v1/agent/* carries an accepted X-Copper-Instance credential (instance key only in open mode, compared in constant time; or an unrevoked, unexpired access key by SHA-256), else 401 instance_key before any body is read. If the mode cannot be read and nothing is cached the gate fails closed (500)."
    scope = [ref.component("core_app")]
}

ael.Invariant("paired_devices_individually_revocable") {
    category = "security"
    title = "Directory mode: every device has its own gate key"
    statement = "In directory mode pairing and SSO sign-in mint a fresh access key bound to the user's email for the new device, so one leaked link can be revoked without re-keying everyone."
    scope = [ref.component("identity")]
    when = [ael.ConfigGate { config = ref.component("identity").config("access_mode"), any_of = ["directory"] }]
}

ael.Invariant("login_failures_indistinguishable") {
    category = "security"
    title = "Login failures indistinguishable"
    statement = "Unknown email and wrong password give the same response and the same Argon2id work (a dummy hash is verified when the user does not exist)."
    scope = [ref.component("identity")]
}

ael.Invariant("session_bound_requests") {
    category = "security"
    title = "Sessions are verified per request"
    statement = "AuthUser verifies sha256(token), expiry and users.disabled in one SQL round trip; password change revokes the user's other sessions, disable/reset revoke all."
    scope = [ref.component("identity")]
}

ael.Invariant("signup_follows_gate_identity") {
    category = "security"
    title = "Signup follows the gate identity"
    statement = "Access key: permitted, email binding enforced, one max_uses use consumed atomically in the signup transaction; instance key: allow_signup; directory mode without a key: 403."
    scope = [ref.component("identity")]
}

ael.Invariant("pairing_code_single_use") {
    category = "security"
    title = "Pairing codes are single-use and device-bound"
    statement = "A pairing code is consumed with UPDATE ... WHERE used_at IS NULL AND expires_at > now() RETURNING inside the session-creating transaction, so two redemptions cannot both succeed; a code minted by agent pairing signs in only its bound device id."
    scope = [ref.component("identity")]
}

ael.Invariant("sso_identity_verified") {
    category = "security"
    title = "SSO identity is verified before an account is touched"
    statement = "Only a verified email in an allowed domain from the configured issuer signs in; redirect URIs are loopback-only (PKCE); unknown accounts are created only with auto_create."
    scope = [ref.component("identity")]
}

ael.State(ref.component("identity"), "sessions") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "mvcc"
    title = "Sessions"
    statement = "sessions rows keyed by token_sha256 with a sliding 90-day expires_at (slid at most once a minute); cascade from devices and users."
    preserves = [ref.invariant("credentials_stored_as_sha256")]
}

ael.State(ref.component("identity"), "access_keys") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "mvcc"
    title = "Access keys"
    statement = "Per-person ck_ gate credentials stored as key_sha256 with label, email binding, expiry, revocation and uses/max_uses; looked up per request, never cached."
    preserves = [ref.invariant("credentials_stored_as_sha256")]
}

ael.State(ref.component("identity"), "access_mode_cache") {
    form = "cache"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    invalidation = "5 s TTL (ACCESS_MODE_TTL); AccessModeCache::clear on the process that changed the mode."
    consistency = "A mode switch takes effect within 5 s on other processes, immediately on the one that made it."
    title = "Access mode cache"
    statement = "In-process cache of server_settings.access_mode read by the instance gate."
}

security.Bind(ref.component("identity").state("sessions")) { integrity = "validated", confidentiality = "secret" }
security.Bind(ref.component("identity").state("access_keys")) { integrity = "validated", confidentiality = "secret" }

ael.Operation(ref.component("core_app"), "instance_gate") {
    interface = ref.interface("v1_http")
    title = "Instance gate"
    statement = "Middleware on /v1: accepts the instance key (open mode) or an access key and attaches GateIdentity; skips the listed ungated routes."
    calls = [ref.component("identity").operation("current_access_mode"), ref.component("identity").operation("lookup_access_key")]
    effects = ["io"]
    pre = ["Request path starts with /v1."]
    post = ["GateIdentity is in request extensions for every gated route that reaches a handler."]
    errors = {
        instance_key = "401 for any /v1 path (unknown routes too) without an accepted credential; body never read."
        Internal = "500 when the access mode cannot be read and nothing is cached (fails closed)."
    }
    preserves = [ref.invariant("gate_before_v1")]
}

ael.Operation(ref.component("core_app"), "auth_rate_limit") {
    interface = ref.interface("v1_http")
    title = "Auth rate limit"
    statement = "GCRA per client IP (IPv6 by /64) on /v1/auth/* except GET /me, GET /sso and pairing management; X-Forwarded-For only with trust_proxy."
    post = ["Over-limit requests get 429 with Retry-After before reaching the handler."]
}

ael.Operation(ref.component("identity"), "current_access_mode") {
    title = "Current access mode"
    statement = "access::access_mode: the cached mode, reloaded from server_settings after the 5 s TTL."
    reads = [ref.component("identity").state("access_mode_cache")]
    effects = ["io"]
    errors = {Internal = "Database unreadable or access_mode row invalid, and nothing cached: the gate fails closed."}
    preserves = [ref.invariant("access_mode_fails_closed")]
}

ael.Operation(ref.component("identity"), "revoke_sessions") {
    title = "Revoke a user's sessions"
    statement = "auth::revoke_sessions: deletes every session of a user (admin disable and password reset, CLI disable/reset, logout all) inside the caller's transaction."
    writes = [ref.component("identity").state("sessions")]
    effects = ["io"]
    preserves = [ref.invariant("session_bound_requests")]
}

ael.Operation(ref.component("identity"), "lookup_access_key") {
    title = "Look up access key"
    statement = "SHA-256 lookup of a ck_ key that is not revoked and not expired; touches last_used_at at most once a minute."
    reads = [ref.component("identity").state("access_keys")]
    effects = ["io"]
}

ael.Operation(ref.component("identity"), "authenticate_session") {
    interface = ref.interface("v1_http")
    title = "Authenticate session (AuthUser)"
    statement = "Extractor used by every user-facing handler, including the canvas proxy: verifies the bearer token in one statement and slides the session."
    reads = [ref.component("identity").state("sessions")]
    writes = [ref.component("identity").state("sessions")]
    effects = ["io"]
    errors = {Unauthorized = "401 for a missing, malformed, expired, unknown or disabled-user token."}
    preserves = [ref.invariant("session_bound_requests")]
}

ael.Operation(ref.component("identity"), "login") {
    interface = ref.interface("v1_http")
    title = "Login"
    statement = "Email + password login (when password sign-in is on): Argon2id verify on the blocking pool behind a semaphore, then a new session for the device."
    writes = [ref.component("identity").state("sessions")]
    effects = ["io", "blocking"]
    errors = {invalid_credentials = "Same 401 for unknown email and wrong password."}
    preserves = [ref.invariant("login_failures_indistinguishable")]
}

ael.Operation(ref.component("identity"), "signup") {
    interface = ref.interface("v1_http")
    title = "Signup"
    statement = "Creates a user with a wrapped data key and the first session, subject to the gate identity's signup rules."
    writes = [ref.component("identity").state("sessions"), ref.component("identity").state("access_keys")]
    calls = [ref.component("crypto").operation("wrap_key")]
    effects = ["io", "blocking"]
    preserves = [ref.invariant("signup_follows_gate_identity")]
}

ael.Operation(ref.component("identity"), "redeem_pairing") {
    interface = ref.interface("v1_http")
    title = "Redeem pairing code"
    statement = "POST /v1/auth/pair (ungated): consumes a cp_ code and creates the session plus, in directory mode, a fresh email-bound access key."
    writes = [ref.component("identity").state("sessions"), ref.component("identity").state("access_keys")]
    effects = ["io"]
    preserves = [ref.invariant("pairing_code_single_use"), ref.invariant("paired_devices_individually_revocable")]
}

ael.Operation(ref.component("identity"), "sso_sign_in") {
    interface = ref.interface("v1_http")
    title = "SSO sign-in"
    statement = "POST /v1/auth/sso/{id} (ungated): exchanges the PKCE code with Google/OIDC, checks claims, links or creates the account and issues a session (and a gate key in directory mode)."
    writes = [ref.component("identity").state("sessions"), ref.component("identity").state("access_keys")]
    effects = ["io"]
    errors = {sso_failed = "Provider exchange or claim check failed; no account, session or key is written."}
    preserves = [ref.invariant("sso_identity_verified"), ref.invariant("paired_devices_individually_revocable")]
}

ael.Flow("v1_request_path") {
    mode = "pipeline"
    title = "/v1 request path"
    statement = "Layer order of every Copper request (docs/architecture.md Request path)."
    trigger = "HTTPS request to /v1"
    steps = [
        "observe::track opens the span (query string never logged)"
        ref.component("core_app").operation("instance_gate")
        ref.component("core_app").operation("auth_rate_limit")
        ref.component("identity").operation("authenticate_session")
        "route handler (user-scoped queries)"
    ]
    preserves = [ref.invariant("gate_before_v1")]
}

security.Bind(ref.component("core_app").operation("instance_gate")) { sanitizes = [ref.invariant("gate_before_v1")] }
security.Bind(ref.component("identity").operation("authenticate_session")) { sanitizes = [ref.invariant("session_bound_requests")] }
security.Bind(ref.component("identity").operation("login")) { sanitizes = [ref.invariant("login_failures_indistinguishable")] }
security.Bind(ref.component("identity").operation("signup")) { sanitizes = [ref.invariant("signup_follows_gate_identity")] }
security.Bind(ref.component("identity").operation("redeem_pairing")) { sanitizes = [ref.invariant("pairing_code_single_use")] }
security.Bind(ref.component("identity").operation("sso_sign_in")) { sanitizes = [ref.invariant("sso_identity_verified")] }

impl.Bind(ref.component("identity").config("access_mode")) { code = [impl.symbol("load_access_mode")] }
impl.Bind(ref.component("identity").state("access_mode_cache")) { code = [impl.symbol("AccessModeCache")] }
impl.Bind(ref.component("core_app").operation("instance_gate")) {
    code = [impl.symbol("instance_gate"), impl.symbol("instance_key_matches")]
    verified_by = [impl.symbol("instance_gate", file = "crates/copper-cloud/tests/api.rs"), impl.symbol("gated_paths"), impl.symbol("key_compare")]
}
impl.Bind(ref.component("core_app").operation("auth_rate_limit")) {
    code = [impl.symbol("auth_rate_limit")]
    verified_by = [impl.symbol("auth_rate_limit", file = "crates/copper-cloud/tests/api.rs"), impl.symbol("limiter_counts_per_ip_and_v6_prefix")]
}
impl.Bind(ref.component("identity").operation("current_access_mode")) { code = [impl.symbol("access_mode")], verified_by = [impl.symbol("cache_expires_and_clears")] }
impl.Bind(ref.component("identity").operation("lookup_access_key")) { code = [impl.symbol("lookup_access_key")] }
impl.Bind(ref.component("identity").operation("revoke_sessions")) { code = [impl.symbol("revoke_sessions")], verified_by = [impl.symbol("admin_api_disable_and_delete_close_the_users_streams_and_calls")] }
impl.Bind(ref.component("identity").operation("authenticate_session")) { code = [impl.symbol("AuthUser::from_request_parts")] }
impl.Bind(ref.component("identity").operation("login")) { code = [impl.symbol("login", file = "crates/core/src/auth.rs"), impl.symbol("verify_password")] }
impl.Bind(ref.component("identity").operation("signup")) { code = [impl.symbol("signup"), impl.symbol("check_signup_gate")] }
impl.Bind(ref.component("identity").operation("redeem_pairing")) { code = [impl.symbol("pair")] }
impl.Bind(ref.component("identity").operation("sso_sign_in")) { code = [impl.symbol("sso_sign_in"), impl.symbol("check_claims")] }

impl.Bind(ref.invariant("access_mode_fails_closed")) { verified_by = [impl.symbol("invalid_access_mode_fails_closed")] }
impl.Bind(ref.invariant("gate_before_v1")) {
    verified_by = [impl.symbol("directory_mode_gate"), impl.symbol("open_mode_accepts_instance_key_and_access_keys"), impl.symbol("access_mode_is_cached_for_the_ttl")]
}
impl.Bind(ref.invariant("paired_devices_individually_revocable")) {
    verified_by = [impl.symbol("pairing_directory_mode_mints_an_access_key"), impl.symbol("directory_mode_signs_in_with_a_minted_gate_key")]
}
impl.Bind(ref.invariant("login_failures_indistinguishable")) {
    verified_by = [impl.symbol("signup_login_me_logout"), impl.symbol("hash_and_verify")]
}
impl.Bind(ref.invariant("session_bound_requests")) {
    verified_by = [impl.symbol("password_change_revokes_other_sessions"), impl.symbol("token_plausibility")]
}
impl.Bind(ref.invariant("signup_follows_gate_identity")) {
    verified_by = [impl.symbol("signup_policy"), impl.symbol("max_uses_and_email_binding")]
}
impl.Bind(ref.invariant("pairing_code_single_use")) {
    verified_by = [impl.symbol("pairing_open_mode"), impl.symbol("agent_pairing_end_to_end")]
}
impl.Bind(ref.invariant("sso_identity_verified")) {
    verified_by = [impl.symbol("google_claims_are_checked"), impl.symbol("redirect_uris_are_loopback_only"), impl.symbol("sign_in_rejections")]
}
