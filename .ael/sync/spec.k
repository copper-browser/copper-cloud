import ael
import ael.impl
import ael.ref
import packs.security as security

# R3/R4: sealed sync data plane (docs/architecture.md "Sync semantics", "Encryption at rest").

# --- crypto ----------------------------------------------------------------------------------

ael.State(ref.component("crypto"), "kek") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "immutable"
    title = "Key-encryption key"
    statement = "HKDF-SHA256(master_key, KEK_INFO) derived once at startup (AppState::new); never logged (Debug redacts)."
}
security.Bind(ref.component("crypto").state("kek")) { confidentiality = "secret" }

ael.Operation(ref.component("crypto"), "seal") {
    title = "Seal"
    statement = "AES-256-GCM seal under a data key with caller AAD; fresh random 12-byte nonce per call."
    reads = [ref.component("crypto").state("kek")]
    post = ["Output is nonce(12) || ciphertext || tag (sealed_len bytes)."]
    effects = {forbids = ["io"]}
    preserves = [ref.invariant("aad_binds_owner_and_domain")]
}

ael.Operation(ref.component("crypto"), "open") {
    title = "Open"
    statement = "AES-256-GCM open; any tag, AAD or key mismatch is an error, never garbage plaintext."
    reads = [ref.component("crypto").state("kek")]
    effects = {forbids = ["io"]}
    errors = {Internal = "Tampered blob, wrong AAD (row moved between users/domains) or wrong master key."}
    preserves = [ref.invariant("aad_binds_owner_and_domain")]
}

ael.Operation(ref.component("crypto"), "wrap_key") {
    title = "Wrap / unwrap data key"
    statement = "Wraps a random 32-byte data key under the KEK (60-byte users.data_key_wrapped) and unwraps it per sync request."
    reads = [ref.component("crypto").state("kek")]
    effects = {forbids = ["io"]}
}

# --- sync ------------------------------------------------------------------------------------

ael.State(ref.component("sync"), "sync_docs") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "atomic"
    consistency = "Per-(user, domain) compare-and-set on version in one SQL statement; losers get 409 with the server copy."
    title = "Sync docs + revisions"
    statement = "sync_docs (user_id, domain): sealed payload, version, last-writer device; sync_doc_revisions keeps the last DOC_REVISIONS_KEPT (20) replaced versions."
    preserves = [ref.invariant("doc_writes_no_lost_update")]
}

ael.State(ref.component("sync"), "history") {
    form = "log"
    persistence = "disk"
    access = "owner_only"
    concurrency = "append_only"
    consistency = "seq is a bigserial total order per instance and the pull cursor."
    title = "History"
    statement = "Append-only sealed history rows (seq, user_id, device_id, visited_at, payload); owners may delete by metadata only."
    preserves = [ref.invariant("history_seq_never_reused")]
}

ael.State(ref.component("platform"), "events") {
    form = "stream"
    persistence = "memory"
    access = "shared_write"
    concurrency = "mutex"
    title = "Per-user event fan-out"
    statement = "tokio broadcast per user (doc, history, history_deleted, canvas); a lagging SSE stream gets resync. Single process by design."
}

security.Bind(ref.component("sync").state("sync_docs")) { integrity = "validated", confidentiality = "secret" }
security.Bind(ref.component("sync").state("history")) { integrity = "validated", confidentiality = "secret" }

ael.Invariant("doc_writes_no_lost_update") {
    category = "consistency"
    title = "No lost doc updates"
    statement = "A doc write names its base version and applies only if that is still current (UPDATE ... WHERE version = $base / INSERT ... ON CONFLICT DO NOTHING, one statement); otherwise 409 with the current copy."
    scope = [ref.component("sync")]
}

ael.Invariant("history_seq_never_reused") {
    category = "consistency"
    title = "History seq never reused"
    statement = "seq values are never reused, so pull cursors stay valid across deletes."
    scope = [ref.component("sync")]
}

ael.Invariant("history_delete_never_opens_payloads") {
    category = "security"
    title = "History deletes never open payloads"
    statement = "DELETE /v1/sync/history selects rows by seq list, visited_at window and/or device only, in one DELETE, without unwrapping the data key or reading payload content."
    scope = [ref.component("sync")]
}

ael.Invariant("device_delete_revokes_everything") {
    category = "security"
    title = "Device delete revokes everything of the device"
    statement = "Deleting a device removes its sessions (FK cascade), its tabs:<id> doc and revisions, and its agent link + tokens in one transaction, then fails its calls in the Hub."
    scope = [ref.component("identity"), ref.component("admin_api"), ref.component("device_agent")]
}

ael.Operation(ref.component("sync"), "put_doc") {
    interface = ref.interface("v1_http")
    title = "Put doc"
    statement = "PUT /v1/sync/docs/{domain}: validates domain and size, enforces tabs:<device_id> ownership, seals and CAS-writes the doc, keeps the replaced version as a revision, publishes doc."
    calls = [ref.component("crypto").operation("seal"), ref.component("identity").operation("authenticate_session")]
    reads = [ref.component("sync").state("sync_docs")]
    writes = [ref.component("sync").state("sync_docs"), ref.component("platform").state("events")]
    effects = ["io"]
    pre = ["Caller holds a gate credential and a live session (KeyedUser)."]
    post = ["On 200 the write is committed in Postgres before the doc event is published."]
    errors = {
        Conflict = "409 with the current server copy when base version is stale; nothing written."
        Forbidden = "tabs:<id> written by a session of another device."
        PayloadTooLarge = "Body over doc_body_limit; rejected before parsing."
    }
    preserves = [ref.invariant("doc_writes_no_lost_update"), ref.invariant("user_scoped_data")]
}

ael.Operation(ref.component("sync"), "push_history") {
    interface = ref.interface("v1_http")
    title = "Push history"
    statement = "POST /v1/sync/history: checks each entry, seals the good ones and inserts them in one INSERT ... SELECT FROM UNNEST; bad entries are reported, not fatal."
    calls = [ref.component("crypto").operation("seal")]
    writes = [ref.component("sync").state("history"), ref.component("platform").state("events")]
    effects = ["io"]
    post = ["Accepted rows are durable before the response and the history event."]
    preserves = [ref.invariant("user_scoped_data")]
}

ael.Operation(ref.component("sync"), "pull_history") {
    interface = ref.interface("v1_http")
    title = "Pull history"
    statement = "GET /v1/sync/history?after=seq: the caller's rows after the cursor, opened and spliced into the response without re-parsing."
    calls = [ref.component("crypto").operation("open")]
    reads = [ref.component("sync").state("history")]
    effects = ["io"]
    preserves = [ref.invariant("user_scoped_data"), ref.invariant("history_seq_never_reused")]
}

ael.Operation(ref.component("sync"), "delete_history") {
    interface = ref.interface("v1_http")
    title = "Delete history"
    statement = "DELETE /v1/sync/history (and admin history delete): one metadata-only DELETE for the caller, rate limited per user, publishes history_deleted."
    writes = [ref.component("sync").state("history"), ref.component("platform").state("events")]
    effects = ["io"]
    errors = {BadRequest = "Unknown query parameter, malformed body or over MAX_HISTORY_DELETE_SEQS; nothing deleted."}
    preserves = [ref.invariant("history_delete_never_opens_payloads"), ref.invariant("user_scoped_data")]
}

ael.Operation(ref.component("sync"), "sse_events") {
    interface = ref.interface("v1_http")
    title = "SSE events"
    statement = "GET /v1/sync/events: per-user event: frames, 15 s keepalive, resync on lag; ends on shutdown or when the session dies."
    reads = [ref.component("platform").state("events")]
}

ael.Operation(ref.component("sync"), "delete_tabs_doc") {
    title = "Delete a device's tabs doc"
    statement = "sync::delete_tabs_doc: inside the caller's transaction, deletes the tabs:<device_id> doc and its revisions of the given users."
    writes = [ref.component("sync").state("sync_docs")]
    effects = ["io"]
    pre = ["Caller holds the transaction that deletes the device row."]
    preserves = [ref.invariant("device_delete_revokes_everything")]
}

ael.Operation(ref.component("identity"), "remove_device") {
    interface = ref.interface("v1_http")
    title = "Remove device"
    statement = "auth::remove_device, the one device-delete cascade: deletes the devices row (sessions go by FK cascade), its tabs:<id> doc + revisions and its agent link + tokens in the caller's transaction. Used by DELETE /v1/devices/{id} (the caller's own device) and DELETE /admin/api/devices/{id}."
    calls = [ref.component("sync").operation("delete_tabs_doc"), ref.component("device_agent").operation("revoke_device")]
    writes = [ref.component("identity").state("sessions")]
    post = ["Caller applies RemovedDevice.agent to the hub after commit."]
    effects = ["io"]
    preserves = [ref.invariant("device_delete_revokes_everything"), ref.invariant("user_scoped_data")]
}

security.Bind(ref.component("sync").operation("put_doc")) { sanitizes = [ref.invariant("user_scoped_data")] }
security.Bind(ref.component("sync").operation("push_history")) { sanitizes = [ref.invariant("user_scoped_data")] }
security.Bind(ref.component("sync").operation("pull_history")) { sanitizes = [ref.invariant("user_scoped_data")] }
security.Bind(ref.component("sync").operation("delete_history")) { sanitizes = [ref.invariant("user_scoped_data"), ref.invariant("history_delete_never_opens_payloads")] }
security.Bind(ref.component("identity").operation("remove_device")) { sanitizes = [ref.invariant("user_scoped_data")] }

impl.Bind(ref.component("crypto").state("kek")) { code = [impl.symbol("Crypto::from_master_key")] }
impl.Bind(ref.component("crypto").operation("seal")) { code = [impl.symbol("Crypto::seal")], verified_by = [impl.symbol("seal_open_roundtrip")] }
impl.Bind(ref.component("crypto").operation("open")) { code = [impl.symbol("Crypto::open")], verified_by = [impl.symbol("tamper_detected")] }
impl.Bind(ref.component("crypto").operation("wrap_key")) { code = [impl.symbol("Crypto::wrap_key"), impl.symbol("Crypto::unwrap_key")], verified_by = [impl.symbol("wrap_unwrap")] }

impl.Bind(ref.component("sync").state("sync_docs")) { code = [impl.symbol("replace_doc"), impl.symbol("DOC_REVISIONS_KEPT")] }
impl.Bind(ref.component("sync").state("history")) { code = [impl.symbol("HISTORY_AAD_DOMAIN")] }
impl.Bind(ref.component("platform").state("events")) { code = [impl.symbol("Events")], verified_by = [impl.symbol("fanout_is_per_user")] }

impl.Bind(ref.component("sync").operation("put_doc")) { code = [impl.symbol("put_doc")], verified_by = [impl.symbol("sync_docs_lww"), impl.symbol("sync_doc_size_limit")] }
impl.Bind(ref.component("sync").operation("push_history")) { code = [impl.symbol("push_history")], verified_by = [impl.symbol("history_skips_bad_entries_and_keeps_the_rest")] }
impl.Bind(ref.component("sync").operation("pull_history")) { code = [impl.symbol("pull_history")], verified_by = [impl.symbol("history_push_pull")] }
impl.Bind(ref.component("sync").operation("delete_history")) { code = [impl.symbol("delete_history"), impl.symbol("parse_delete_body")], verified_by = [impl.symbol("delete_seq_cap_and_body_errors"), impl.symbol("delete_is_rate_limited_per_user")] }
impl.Bind(ref.component("sync").operation("sse_events")) { code = [impl.symbol("sse_stream")], verified_by = [impl.symbol("sse_events_on_writes")] }
impl.Bind(ref.component("sync").operation("delete_tabs_doc")) { code = [impl.symbol("delete_tabs_doc")] }
impl.Bind(ref.component("identity").operation("remove_device")) {
    code = [impl.symbol("remove_device"), impl.symbol("RemovedDevice"), impl.symbol("delete_device", file = "crates/core/src/auth.rs")]
    verified_by = [impl.symbol("deleting_the_device_revokes_its_link_and_tokens"), impl.symbol("admin_device_delete_revokes_link_tokens_and_tabs_doc")]
}

impl.Bind(ref.invariant("doc_writes_no_lost_update")) { verified_by = [impl.symbol("sync_docs_lww"), impl.symbol("sync_doc_revisions")] }
impl.Bind(ref.invariant("history_seq_never_reused")) { verified_by = [impl.symbol("pull_cursor_survives_deletes")] }
impl.Bind(ref.invariant("history_delete_never_opens_payloads")) { verified_by = [impl.symbol("history_delete_never_opens_payloads"), impl.symbol("delete_never_depends_on_payload_content")] }
impl.Bind(ref.invariant("device_delete_revokes_everything")) { verified_by = [impl.symbol("deleting_the_device_revokes_its_link_and_tokens"), impl.symbol("admin_device_delete_revokes_link_tokens_and_tabs_doc")] }
