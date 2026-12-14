import ael.change
import ael.ref

change.Change("identity-off-intelligence") {
    title = "Move the audit Actor and URL cleaner out of intelligence"
    statement = "sso.rs and agents.rs import intelligence::Actor and intelligence::clean_url; move both to a small shared module (e.g. crate::audit) so identity no longer depends on intelligence."
    rationale = "intelligence.rs is the second-hottest core file (5 of 32 commits); the trust root should not be recompiled or re-reviewed for AI-key changes, and canvas-link already has its own duplicate admin::Actor."
    base = "main"
    motivated_by = [ref.component("identity")]
    waivers = [
        change.Waiver {
            rule = "arch/forbidden-dep"
            scope = [ref.component("identity")]
            reason = "sso.rs:37/300 and agents.rs:30 still import intelligence::{Actor, clean_url}; delete this waiver when they move."
        }
    ]
}
