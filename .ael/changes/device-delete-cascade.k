import ael.change
import ael.ref

change.Change("device-delete-cascade") {
    title = "One owner for the device-delete cascade"
    statement = "auth.rs::delete_device and admin_api.rs::delete_device each delete the devices row, the tabs:<id> doc + revisions and call device_agent::revoke_device; admin_api also deletes sessions/users rows directly. Move the cascade into one core function (e.g. auth::remove_device(tx, users, id) -> RevokedDevice) that both call."
    rationale = "Two copies of a security cascade drift: the next device-owned table (as device_links was in 0.13.0) must be added twice, and a miss leaves a deleted device with live credentials. Raw SQL on identity/sync tables from the server crate also bypasses core's ownership."
    base = "main"
    motivated_by = [ref.invariant("device_delete_revokes_everything")]
    waivers = [
        change.Waiver {
            rule = "arch/state-access"
            scope = [ref.component("identity").operation("remove_device"), ref.component("admin_api").operation("delete_device"), ref.component("admin_api").operation("update_user")]
            reason = "These operations write sync_docs (tabs doc) and sessions rows owned by sync/identity directly with SQL; remove when the cascade and session revocation live behind identity operations."
        }
    ]
}
