import ael
import ael.impl
import ael.ref
import packs.security as security

# R3: admin API trust boundary (docs/security.md "Admin accounts and the admin API", docs/admin-api.md).

ael.Config(ref.component("platform"), "tls_mode") {
    set_at = "boot"
    values = ["self-signed", "acme", "off"]
    default = "self-signed"
    title = "TLS mode"
    statement = "tls.mode: self-signed (pinned fingerprint), acme (Let's Encrypt, optional fallback_self_signed) or off (behind a TLS-terminating proxy only)."
}
impl.Bind(ref.component("platform").config("tls_mode")) { code = [impl.symbol("TlsMode")] }

ael.State(ref.component("admin_api"), "admin_sessions") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "mvcc"
    title = "Admin sessions"
    statement = "admin_sessions keyed by token_sha256 with a fixed 7-day expires_at; password change revokes the admin's other sessions."
    preserves = [ref.invariant("credentials_stored_as_sha256")]
}

ael.State(ref.component("admin_api"), "admin_audit") {
    form = "log"
    persistence = "disk"
    access = "owner_only"
    concurrency = "append_only"
    title = "Admin audit log"
    statement = "admin_audit rows (admin_id, action, target, non-secret detail, at) for every admin mutation, login and logout; CLI and intelligence::apply write it too."
    preserves = [ref.invariant("admin_mutations_audited")]
}
security.Bind(ref.component("admin_api").state("admin_sessions")) { integrity = "validated", confidentiality = "secret" }
security.Bind(ref.component("admin_api").state("admin_audit")) { integrity = "validated" }

ael.Invariant("admin_csrf_and_session") {
    category = "security"
    title = "Admin requests need session + CSRF header"
    statement = "Every /admin/api route except login needs a valid cc_admin session; every non-GET needs X-Requested-With: copper-cloud-portal (403 csrf otherwise); responses are Cache-Control: no-store; the admin API is not behind the instance gate."
    scope = [ref.component("admin_api")]
}

ael.Invariant("admin_cookie_secure") {
    category = "security"
    title = "Admin cookie is Secure"
    statement = "cc_admin is HttpOnly; SameSite=Strict; Path=/admin and Secure; Secure is omitted only with tls.mode = off."
    scope = [ref.component("admin_api")]
    when = [ael.ConfigGate { config = ref.component("platform").config("tls_mode"), any_of = ["self-signed", "acme"] }]
}

ael.Invariant("admin_mutations_audited") {
    category = "security"
    title = "Admin mutations are audited"
    statement = "Every admin mutation (including login/logout) writes an admin_audit row with non-secret detail in the same request."
    scope = [ref.component("admin_api")]
}

ael.Invariant("admin_login_constant_work") {
    category = "security"
    title = "Admin login is constant-work and rate limited"
    statement = "Unknown email and wrong password are identical and do the same Argon2id work; login has its own per-IP bucket."
    description = "Test gap: admin_login_is_rate_limited_separately guards the separate bucket only; nothing asserts equal work for an unknown admin email."
    scope = [ref.component("admin_api")]
}

ael.Operation(ref.component("admin_api"), "guard") {
    interface = ref.interface("admin_http")
    title = "CSRF + no-store guard"
    statement = "Middleware on /admin/api: rejects non-GET/HEAD/OPTIONS without the CSRF header and stamps no-store on every response."
    errors = {csrf = "403 for a mutation without X-Requested-With: copper-cloud-portal."}
    preserves = [ref.invariant("admin_csrf_and_session")]
}

ael.Operation(ref.component("admin_api"), "authenticate_admin") {
    interface = ref.interface("admin_http")
    title = "Authenticate admin (AdminSession)"
    statement = "Extractor: token-shaped cc_admin cookie -> sha256 lookup of an unexpired session, touching last_seen_at at most once a minute."
    reads = [ref.component("admin_api").state("admin_sessions")]
    writes = [ref.component("admin_api").state("admin_sessions")]
    effects = ["io"]
    errors = {admin_session = "401 for a missing, malformed or unknown/expired cookie."}
    preserves = [ref.invariant("admin_csrf_and_session")]
}

ael.Operation(ref.component("admin_api"), "admin_login") {
    interface = ref.interface("admin_http")
    title = "Admin login"
    statement = "POST /admin/api/login: Argon2id verify, new session cookie, audit row."
    writes = [ref.component("admin_api").state("admin_sessions"), ref.component("admin_api").state("admin_audit")]
    effects = ["io", "blocking"]
    preserves = [ref.invariant("admin_login_constant_work"), ref.invariant("admin_cookie_secure"), ref.invariant("admin_mutations_audited")]
}

ael.Operation(ref.component("admin_api"), "update_user") {
    interface = ref.interface("admin_http")
    title = "Disable / delete / reset user"
    statement = "PATCH / DELETE /admin/api/users/{id} and reset-password: writes users, revokes all sessions, revokes the user in the hub at once and disconnects or deletes the Canvas Cloud user through the link outbox."
    calls = [ref.component("admin_api").operation("authenticate_admin"), ref.component("device_agent").operation("revoke")]
    writes = [ref.component("identity").state("sessions"), ref.component("admin_api").state("admin_audit")]
    effects = ["io"]
    preserves = [ref.invariant("disable_reaches_hub"), ref.invariant("admin_mutations_audited")]
}

ael.Operation(ref.component("admin_api"), "delete_device") {
    interface = ref.interface("admin_http")
    title = "Delete device (admin)"
    statement = "DELETE /admin/api/devices/{id}: second copy of the device-delete cascade (devices row, tabs doc + revisions, revoke_device) plus an audit row."
    description = "Test gap: deleting_the_device_revokes_its_link_and_tokens drives DELETE /v1/devices only; tests/admin.rs deletes a device via the admin API but asserts neither the tabs doc nor the agent link/token revocation."
    calls = [ref.component("admin_api").operation("authenticate_admin"), ref.component("device_agent").operation("revoke_device")]
    writes = [ref.component("identity").state("sessions"), ref.component("sync").state("sync_docs"), ref.component("admin_api").state("admin_audit")]
    effects = ["io"]
    preserves = [ref.invariant("device_delete_revokes_everything"), ref.invariant("admin_mutations_audited")]
}

ael.Operation(ref.component("admin_api"), "put_intelligence") {
    interface = ref.interface("admin_http")
    title = "Put intelligence settings"
    statement = "PUT /admin/api/intelligence: maps the body (jev, jev_override, router, telemetry, agent, enabled) onto intelligence::Update and returns only the masked view."
    calls = [ref.component("admin_api").operation("authenticate_admin"), ref.component("intelligence").operation("apply")]
    effects = ["io"]
    preserves = [ref.invariant("admin_surfaces_never_return_secrets")]
}

security.Bind(ref.component("admin_api").operation("guard")) { sanitizes = [ref.invariant("admin_csrf_and_session")] }
security.Bind(ref.component("admin_api").operation("authenticate_admin")) { sanitizes = [ref.invariant("admin_csrf_and_session")] }
security.Bind(ref.component("admin_api").operation("admin_login")) { sanitizes = [ref.invariant("admin_login_constant_work")] }
security.Bind(ref.component("admin_api").operation("update_user")) { sanitizes = [ref.invariant("admin_csrf_and_session")] }
security.Bind(ref.component("admin_api").operation("delete_device")) { sanitizes = [ref.invariant("admin_csrf_and_session")] }
security.Bind(ref.component("admin_api").operation("put_intelligence")) { sanitizes = [ref.invariant("admin_csrf_and_session")] }

impl.Bind(ref.component("admin_api").state("admin_sessions")) { code = [impl.symbol("SESSION_SQL")] }
impl.Bind(ref.component("admin_api").state("admin_audit")) { code = [impl.symbol("audit", file = "crates/copper-cloud/src/admin_api.rs")] }
impl.Bind(ref.component("admin_api").operation("guard")) { code = [impl.symbol("guard")] }
impl.Bind(ref.component("admin_api").operation("authenticate_admin")) { code = [impl.symbol("AdminSession::from_request_parts")], verified_by = [impl.symbol("cookie_parsing")] }
impl.Bind(ref.component("admin_api").operation("admin_login")) { code = [impl.symbol("login", file = "crates/copper-cloud/src/admin_api.rs"), impl.symbol("session_cookie")] }
impl.Bind(ref.component("admin_api").operation("update_user")) { code = [impl.symbol("update_user"), impl.symbol("delete_user"), impl.symbol("reset_user_password")] }
impl.Bind(ref.component("admin_api").operation("delete_device")) { code = [impl.symbol("delete_device", file = "crates/copper-cloud/src/admin_api.rs")] }
impl.Bind(ref.component("admin_api").operation("put_intelligence")) { code = [impl.symbol("put_intelligence")] }

impl.Bind(ref.invariant("admin_csrf_and_session")) { verified_by = [impl.symbol("login_logout_me_and_csrf")] }
impl.Bind(ref.invariant("admin_cookie_secure")) { verified_by = [impl.symbol("secure_cookie_unless_tls_off")] }
impl.Bind(ref.invariant("admin_mutations_audited")) { verified_by = [impl.symbol("access_keys_crud_and_settings")] }
impl.Bind(ref.invariant("admin_login_constant_work")) { verified_by = [impl.symbol("admin_login_is_rate_limited_separately")] }
