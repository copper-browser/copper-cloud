import ael
import ael.impl
import ael.ref
import packs.security as security

# R3: device agent relay (docs/architecture.md "Device agent relay", 0.13.0 / 0.13.1 fixes).

ael.Measure("in_flight_calls_per_link") {
    title = "In-flight calls per link"
    statement = "Agent calls handed down to one device link and not yet finished."
    scope = [ref.component("device_agent")]
    unit = "calls"
}

ael.Measure("relay_call_lifetime") {
    title = "Relay call lifetime"
    statement = "Time from tools/call accepted to its final answer to the agent."
    scope = [ref.component("device_agent")]
    unit = "s"
}

ael.State(ref.component("device_agent"), "links") {
    form = "store"
    persistence = "disk"
    access = "owner_only"
    concurrency = "mvcc"
    title = "Device links and agent tokens"
    statement = "device_links ((user_id, device_id) unique, tools manifest, revoked_at; no FK to devices) and agent_tokens (cat_ token_sha256 bound to (user_id, device_id), revoked_at)."
    preserves = [ref.invariant("credentials_stored_as_sha256")]
}
security.Bind(ref.component("device_agent").state("links")) { integrity = "validated", confidentiality = "secret" }

ael.State(ref.component("device_agent"), "hub") {
    form = "model"
    persistence = "memory"
    access = "owner_only"
    concurrency = "mutex"
    phases = ["waiting", "delivered", "finished"]
    transitions = [
        ael.Transition { from = "waiting", to = "delivered", via = [ref.component("device_agent").operation("relay_call")], condition = "link online (stream open, heard within 45 s) and under the per-link cap" }
        ael.Transition { from = "waiting", to = "delivered", via = [ref.component("device_agent").operation("attach_frames")], condition = "a (re)attached stream gets every call still waiting on its link, same id, time left as deadline_ms" }
        ael.Transition { from = "delivered", to = "finished", via = [ref.component("device_agent").operation("post_frames")], condition = "the link's own stream posts the reply" }
        ael.Transition { from = "waiting", to = "finished", via = [ref.component("device_agent").operation("revoke")], condition = "deadline, offline grace, cancel, revoke or shutdown: isError result" }
        ael.Transition { from = "delivered", to = "finished", via = [ref.component("device_agent").operation("revoke")], condition = "deadline, agent went away (cancel sent), revoke or shutdown: isError result" }
    ]
    title = "Relay hub"
    statement = "Per link: current frames stream (mpsc sender, stream id, user, last heartbeat); per req_ id: the waiting call (request frame, deadline, oneshot reply, bounded progress mpsc); per token: its rate bucket. Nothing about calls is persisted."
    preserves = [ref.invariant("relay_call_always_terminates")]
}

ael.Invariant("relay_call_always_terminates") {
    category = "liveness"
    title = "Every relay call ends"
    statement = "Each call waits in its own task: deadline (200 s), offline grace (15 s), revoke and shutdown end it with an isError result whether or not the agent reads; a slow SSE reader loses progress lines (32 buffered), never the response; a frames POST never waits."
    scope = [ref.component("device_agent")]
    bounds = [ael.Bound { measure = ref.measure("relay_call_lifetime"), op = "<=", limit = 200, workload = "default DeviceAgentTuning (relay_deadline)" }]
}

ael.Invariant("per_link_cap") {
    category = "budget"
    title = "Per-link in-flight cap"
    statement = "A link takes at most max_pending_per_link calls; the next is answered busy at once instead of queuing."
    scope = [ref.component("device_agent")]
    bounds = [ael.Bound { measure = ref.measure("in_flight_calls_per_link"), op = "<=", limit = 8, workload = "default DeviceAgentTuning (max_pending_per_link)" }]
}

ael.Invariant("only_link_owner_answers") {
    category = "security"
    title = "Only the link's own stream answers"
    statement = "Frames routes are owner-only (the link's user session); a call is answered only by the stream of the link it was sent to; a superseded stream cannot answer."
    scope = [ref.component("device_agent")]
}

ael.Invariant("agent_token_bound") {
    category = "security"
    title = "Agent tokens are bound and revocable"
    statement = "A cat_ token reaches only its (user, device) link; revoking it, its link, the device or disabling/deleting the user fails its calls in flight; rate limited per token."
    scope = [ref.component("device_agent")]
}

ael.Invariant("disable_reaches_hub") {
    category = "security"
    title = "Disable/delete reaches the running hub"
    statement = "Admin API disable/delete revokes the user's streams and calls at once; CLI changes (another process) are picked up by the user sweep every 10 s while the hub holds anything."
    scope = [ref.component("device_agent"), ref.component("admin_api")]
}

ael.Invariant("relay_logs_carry_no_payloads") {
    category = "security"
    title = "Relay logs carry no payloads"
    statement = "One log line per call; it never carries tool arguments or results."
    scope = [ref.component("device_agent")]
}

ael.Operation(ref.component("device_agent"), "relay_call") {
    interface = ref.interface("agent_mcp")
    title = "Relay tools/call"
    statement = "POST /v1/agent/mcp (ungated, cat_ bearer): authenticates the token, rate limits, begins a call in the Hub and answers JSON or SSE; dropping the answer sends the device a cancel."
    reads = [ref.component("device_agent").state("links")]
    writes = [ref.component("device_agent").state("hub")]
    effects = ["io"]
    errors = {
        bad_token = "401 for unknown, revoked or disabled-user tokens."
        busy = "isError result at once when the link is over the per-link cap."
        offline = "isError result at once when the link is not online."
    }
    preserves = [ref.invariant("agent_token_bound"), ref.invariant("per_link_cap"), ref.invariant("relay_logs_carry_no_payloads")]
}

ael.Operation(ref.component("device_agent"), "attach_frames") {
    interface = ref.interface("v1_http")
    title = "Attach frames stream"
    statement = "GET /v1/me/links/{id}/frames (phone, session-authenticated): attaches as the link's stream (superseding the old one) and re-sends pending calls; ends when the session dies."
    reads = [ref.component("device_agent").state("links")]
    writes = [ref.component("device_agent").state("hub")]
    calls = [ref.component("identity").operation("authenticate_session")]
    effects = ["io"]
    preserves = [ref.invariant("only_link_owner_answers")]
}

ael.Operation(ref.component("device_agent"), "post_frames") {
    interface = ref.interface("v1_http")
    title = "Post frames"
    statement = "POST /v1/me/links/{id}/frames: hello/ping/progress/reply frames from the link's own stream; never waits on the agent."
    writes = [ref.component("device_agent").state("hub")]
    calls = [ref.component("identity").operation("authenticate_session")]
    effects = ["io"]
    preserves = [ref.invariant("only_link_owner_answers"), ref.invariant("relay_call_always_terminates")]
}

ael.Operation(ref.component("device_agent"), "revoke") {
    title = "Revoke user / device in the hub"
    statement = "revoke_user (admin API, user sweep) and revoke_device (inside the device-delete transaction, applied to the hub after commit) close streams, fail calls and forget rate buckets."
    writes = [ref.component("device_agent").state("hub"), ref.component("device_agent").state("links")]
    effects = ["io"]
    preserves = [ref.invariant("disable_reaches_hub"), ref.invariant("agent_token_bound")]
}

ael.Operation(ref.component("device_agent"), "revoke_device") {
    title = "Revoke device's link and tokens"
    statement = "Inside the caller's transaction: sets revoked_at on the device's link and agent tokens and returns what to apply to the hub after commit."
    writes = [ref.component("device_agent").state("links")]
    effects = ["io"]
    pre = ["Caller holds an open transaction that also deletes the device row."]
    post = ["Caller must call RevokedDevice::apply on the hub after commit."]
    preserves = [ref.invariant("device_delete_revokes_everything")]
}

ael.Flow("user_revocation_sweep") {
    mode = "reconcile"
    title = "User revocation sweep"
    statement = "Every 10 s, only while the hub holds anything, re-reads the hub's users and revokes the ones disabled or deleted outside this process (copper-cloud admin ...)."
    trigger = "start_user_sweep interval"
    watches = [ref.component("device_agent").state("hub")]
    steps = [
        "load the hub's user ids still enabled in Postgres"
        ref.component("device_agent").operation("revoke")
    ]
    preserves = [ref.invariant("disable_reaches_hub")]
}

security.Bind(ref.component("device_agent").operation("relay_call")) { sanitizes = [ref.invariant("agent_token_bound")] }
security.Bind(ref.component("device_agent").operation("attach_frames")) { sanitizes = [ref.invariant("only_link_owner_answers")] }
security.Bind(ref.component("device_agent").operation("post_frames")) { sanitizes = [ref.invariant("only_link_owner_answers")] }

impl.Bind(ref.component("device_agent").state("links")) { code = [impl.symbol("LINK_SQL"), impl.symbol("TOKEN_SQL")] }
impl.Bind(ref.component("device_agent").state("hub")) { code = [impl.symbol("Hub")] }
impl.Bind(ref.component("device_agent").operation("relay_call")) {
    code = [impl.symbol("relay"), impl.symbol("Hub::begin"), impl.symbol("AgentCaller::from_request_parts")]
    verified_by = [impl.symbol("relayed_call_json_round_trip"), impl.symbol("relayed_call_sse_answer_with_progress")]
}
impl.Bind(ref.component("device_agent").operation("attach_frames")) {
    code = [impl.symbol("open_frames"), impl.symbol("Hub::attach")]
    verified_by = [impl.symbol("a_replaced_stream_gets_the_pending_request_again"), impl.symbol("a_new_stream_gets_the_calls_still_waiting")]
}
impl.Bind(ref.component("device_agent").operation("post_frames")) {
    code = [impl.symbol("post_frames"), impl.symbol("Hub::reply")]
    verified_by = [impl.symbol("large_frames_bodies_are_accepted")]
}
impl.Bind(ref.component("device_agent").operation("revoke")) {
    code = [impl.symbol("revoke_user", file = "crates/core/src/device_agent/mod.rs"), impl.symbol("Hub::revoke_user")]
    verified_by = [impl.symbol("revoke_user_closes_streams_fails_calls_and_forgets_rate_limits")]
}
impl.Bind(ref.component("device_agent").operation("revoke_device")) {
    code = [impl.symbol("revoke_device"), impl.symbol("RevokedDevice::apply")]
}
impl.Bind(ref.flow("user_revocation_sweep")) {
    code = [impl.symbol("start_user_sweep"), impl.symbol("sweep_users")]
    verified_by = [impl.symbol("cli_disable_and_delete_reach_the_running_server_through_the_sweep")]
}

impl.Bind(ref.measure("in_flight_calls_per_link")) { verified_by = [impl.symbol("busy_past_the_per_link_cap"), impl.symbol("calls_past_the_per_link_cap_answer_busy_at_once")] }
impl.Bind(ref.measure("relay_call_lifetime")) { verified_by = [impl.symbol("deadline_cancels_the_call_on_the_device"), impl.symbol("an_agent_that_never_reads_its_answer_still_ends_at_the_deadline")] }
impl.Bind(ref.invariant("relay_call_always_terminates")) {
    verified_by = [impl.symbol("an_agent_that_never_reads_its_answer_still_ends_at_the_deadline"), impl.symbol("agent_going_away_cancels_the_call_on_the_device"), impl.symbol("progress_never_waits_for_a_slow_call"), impl.symbol("online_needs_heartbeats_and_a_closed_stream_fails_the_call")]
}
impl.Bind(ref.invariant("per_link_cap")) { verified_by = [impl.symbol("busy_past_the_per_link_cap")] }
impl.Bind(ref.invariant("only_link_owner_answers")) { verified_by = [impl.symbol("calls_go_to_the_link_and_only_it_may_answer"), impl.symbol("frames_owner_only_hello_ping_and_superseded")] }
impl.Bind(ref.invariant("agent_token_bound")) { verified_by = [impl.symbol("revoking_a_token_fails_its_call_in_flight"), impl.symbol("agent_rate_limit_is_per_token"), impl.symbol("agent_routes_skip_the_gate_every_other_route_keeps_it")] }
impl.Bind(ref.invariant("disable_reaches_hub")) { verified_by = [impl.symbol("admin_api_disable_and_delete_close_the_users_streams_and_calls"), impl.symbol("cli_disable_and_delete_reach_the_running_server_through_the_sweep")] }
impl.Bind(ref.invariant("relay_logs_carry_no_payloads")) { verified_by = [impl.symbol("one_log_line_per_call_never_arguments_or_results")] }
