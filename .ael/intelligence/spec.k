import ael
import ael.impl
import ael.ref
import packs.security as security

# R3: cloud-wide AI keys, staged Jev rollout with fallback (CHANGELOG 0.14.0, docs/security.md).

ael.Config(ref.component("intelligence"), "enabled") {
    set_at = "dynamic"
    values = ["true", "false"]
    title = "Key sharing enabled"
    statement = "intelligence_settings.enabled: false withholds jev/router/telemetry from users without deleting them; the agent budget is still served."
}

ael.State(ref.component("intelligence"), "settings") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "mutex"
    phases = ["unset", "primary", "staged"]
    transitions = [
        ael.Transition { from = "unset", to = "primary", via = [ref.component("intelligence").operation("apply")], condition = "a jev key is stored" }
        ael.Transition { from = "primary", to = "staged", via = [ref.component("intelligence").operation("apply")], condition = "a jev_override block is stored" }
        ael.Transition { from = "staged", to = "primary", via = [ref.component("intelligence").operation("apply")], condition = "jev_override is cleared (clear --jev-override)" }
        ael.Transition { from = "primary", to = "unset", via = [ref.component("intelligence").operation("clear")], condition = "all keys cleared" }
        ael.Transition { from = "staged", to = "unset", via = [ref.component("intelligence").operation("clear")], condition = "all keys cleared" }
    ]
    title = "Intelligence settings"
    statement = "Singleton intelligence_settings row: KEK-wrapped data key, sealed jev / jev_override / router / telemetry keys (AAD intelligence:*), plaintext endpoints, models, override emails + min_version and agent_max_turns. Writes take SELECT ... FOR UPDATE."
}
security.Bind(ref.component("intelligence").state("settings")) { integrity = "validated", confidentiality = "secret" }

ael.Invariant("staged_override_fails_closed") {
    category = "safety"
    title = "Staged Jev override fails closed"
    statement = "The jev_override block is served only to accounts in its email list (empty list = all) whose User-Agent Copper/<ver> is >= min_version; a missing or unparseable User-Agent gets the primary. The primary is attached as jev.fallback."
    scope = [ref.component("intelligence")]
}

ael.Invariant("staged_override_is_scoped") {
    category = "safety"
    title = "Staged overrides are scoped and backed by a primary"
    statement = "apply never stores a jev_override with neither emails nor min_version (min_version 0 is the explicit every-Copper form), nor one without a primary jev to fall back to (setting it or clearing jev while it is stored is 400), so a staged endpoint never becomes a silent full cut-over without fallback."
    scope = [ref.component("intelligence")]
}

ael.Invariant("intelligence_requires_session") {
    category = "security"
    title = "Keys only to signed-in users"
    statement = "GET /v1/intelligence needs the gate credential and a live session (disabled users have none), answers Cache-Control: no-store, and withholds keys when enabled=false."
    scope = [ref.component("intelligence")]
    when = [ael.ConfigGate { config = ref.component("intelligence").config("enabled"), any_of = ["true"] }]
}

ael.Invariant("router_url_never_defaulted") {
    category = "safety"
    title = "Router URL never defaulted"
    statement = "A new router key requires an explicit router URL; a stored URL is kept across key rotations and never replaced by a default."
    scope = [ref.component("intelligence")]
}

ael.Invariant("agent_budget_independent_of_keys") {
    category = "consistency"
    title = "Agent budget independent of keys"
    statement = "agent.max_turns (1-500 or unset) is served to every signed-in user whether or not keys are stored or sharing is enabled."
    scope = [ref.component("intelligence")]
}

ael.Decision("intelligence_keys_shared_in_clear") {
    title = "Instance AI keys are handed to every user in clear"
    statement = "Every signed-in Copper receives the instance's Jev/router keys from GET /v1/intelligence; admin surfaces are write-only (last four characters)."
    rationale = "docs/security.md: the keys are shared credentials of the instance so nobody pastes keys by hand; anyone who can sign in can copy them, so admins should use scoped, budgeted virtual keys and rotate by setting a new key."
    governs = [ref.component("intelligence")]
}

ael.Decision("fallback_in_payload") {
    title = "Staged rollout ships its own fallback"
    statement = "A matching account gets the override as jev and the primary as jev.fallback, so an updated Copper fails back on error without a second request."
    rationale = "CHANGELOG 0.14.0 (#13): per-account / min-version staged Jev rollout with automatic fallback; older Coppers ignore the extra field."
    governs = [ref.component("intelligence").state("settings"), ref.component("intelligence").operation("serve_user_view")]
}

ael.Operation(ref.component("intelligence"), "apply") {
    title = "Apply settings update"
    statement = "Shared writer for PUT /admin/api/intelligence and copper-cloud intelligence set: validates and merges each block (Change: keep / set / clear), seals keys, writes updated_at/by and an admin_audit row in one transaction."
    reads = [ref.component("intelligence").state("settings")]
    writes = [ref.component("intelligence").state("settings")]
    calls = [ref.component("crypto").operation("seal")]
    effects = ["io"]
    errors = {BadRequest = "Invalid URL, model, key length, email list (> MAX_EMAILS), min_version or max_turns; a jev_override with no emails and no min_version or without a primary jev; nothing written."}
    preserves = [ref.invariant("router_url_never_defaulted"), ref.invariant("admin_surfaces_never_return_secrets"), ref.invariant("staged_override_is_scoped")]
}

ael.Operation(ref.component("intelligence"), "clear") {
    title = "Clear settings"
    statement = "copper-cloud intelligence clear / DELETE /admin/api/intelligence: removes keys (keeps the row while agent_max_turns is set) and audits."
    writes = [ref.component("intelligence").state("settings")]
    effects = ["io"]
}

ael.Operation(ref.component("intelligence"), "serve_user_view") {
    interface = ref.interface("v1_http")
    title = "Serve user view"
    statement = "GET /v1/intelligence: loads and opens the settings, picks primary vs override for (email, User-Agent version), adds telemetry and the agent budget; read audited at most once per user per hour."
    reads = [ref.component("intelligence").state("settings")]
    calls = [ref.component("identity").operation("authenticate_session"), ref.component("crypto").operation("open")]
    effects = ["io"]
    errors = {Internal = "Sealed keys cannot be opened (wrong master key): 500, never partial keys."}
    preserves = [ref.invariant("staged_override_fails_closed"), ref.invariant("intelligence_requires_session"), ref.invariant("agent_budget_independent_of_keys")]
}

security.Bind(ref.component("intelligence").operation("serve_user_view")) { sanitizes = [ref.invariant("intelligence_requires_session")] }

impl.Bind(ref.component("intelligence").config("enabled")) { code = [impl.symbol("Settings::user_view_for")] }
impl.Bind(ref.component("intelligence").state("settings")) { code = [impl.symbol("Settings", file = "crates/core/src/intelligence.rs"), impl.symbol("JevOverride")] }
impl.Bind(ref.component("intelligence").operation("apply")) { code = [impl.symbol("apply"), impl.symbol("merge_jev_override"), impl.symbol("merge_router")] }
impl.Bind(ref.component("intelligence").operation("clear")) { code = [impl.symbol("clear")] }
impl.Bind(ref.component("intelligence").operation("serve_user_view")) {
    code = [impl.symbol("get_intelligence", file = "crates/core/src/intelligence.rs"), impl.symbol("JevOverride::matches"), impl.symbol("parse_client_version")]
    verified_by = [impl.symbol("user_view_contract")]
}

impl.Bind(ref.invariant("staged_override_fails_closed")) {
    verified_by = [impl.symbol("staged_override_gates_by_email_and_version_with_fallback"), impl.symbol("parses_copper_user_agent_and_compares_versions"), impl.symbol("staged_override_and_telemetry_over_http")]
}
impl.Bind(ref.invariant("staged_override_is_scoped")) { verified_by = [impl.symbol("staged_override_and_telemetry_over_http")] }
impl.Bind(ref.invariant("intelligence_requires_session")) {
    verified_by = [impl.symbol("intelligence_keys_end_to_end"), impl.symbol("intelligence_works_with_access_keys_and_survives_wrong_master_key")]
}
impl.Bind(ref.invariant("router_url_never_defaulted")) {
    verified_by = [impl.symbol("router_url_is_required_for_a_new_block_and_kept_after"), impl.symbol("configured_router_url_is_preserved_and_never_defaulted")]
}
impl.Bind(ref.invariant("agent_budget_independent_of_keys")) {
    verified_by = [impl.symbol("agent_is_served_independently_of_keys"), impl.symbol("agent_max_turns_is_org_wide_and_independent_of_keys")]
}
