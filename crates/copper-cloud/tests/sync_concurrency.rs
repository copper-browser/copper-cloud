//! Overlapping history pushes and clients that hang up mid-write: a pull cursor never skips
//! rows, and every committed write is announced on the user's event stream.

mod common;

use std::time::Duration;

use common::{new_device, session_from, start, Session, TestServer, PASSWORD};
use copper_cloud_core::events::Event;
use reqwest::Method;
use serde_json::{json, Value};
use tokio::io::AsyncWriteExt as _;

/// Advisory lock key that holds one device's push open between its insert and its commit.
const HOLD: i64 = 0x7e57;

async fn push(s: &TestServer, who: &Session, urls: &[&str]) {
    let entries: Vec<Value> = urls.iter().map(|u| json!({ "url": u })).collect();
    let r = s
        .authed(Method::POST, "/v1/sync/history", who)
        .json(&json!({ "entries": entries }))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 200);
}

/// `(urls, next)` of everything after `since`.
async fn pull(s: &TestServer, who: &Session, since: i64) -> (Vec<String>, i64) {
    let page: Value = s
        .authed(Method::GET, &format!("/v1/sync/history?since={since}"), who)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let urls = page["entries"].as_array().unwrap().iter();
    (
        urls.map(|e| e["payload"]["url"].as_str().unwrap().to_owned())
            .collect(),
        page["next"].as_i64().unwrap(),
    )
}

/// Wait until a statement of the server waits for a lock this test holds.
async fn wait_blocked(s: &TestServer) {
    for _ in 0..200 {
        let blocked: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM pg_stat_activity
             WHERE datname = current_database() AND wait_event_type = 'Lock')",
        )
        .fetch_one(&s.state.db)
        .await
        .unwrap();
        if blocked {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("the write never reached the lock");
}

#[tokio::test]
async fn a_pull_cursor_never_passes_an_uncommitted_push() {
    let s = start().await;
    let a = s.signup("ana@example.com", PASSWORD, &new_device()).await;
    let mut others = Vec::new();
    for _ in 0..2 {
        let r = s.login("ana@example.com", PASSWORD, &new_device()).await;
        others.push(session_from(&r.json().await.unwrap()));
    }
    let (b, c) = (&others[0], &others[1]);

    // Device A's rows get their seqs, then its push stays uncommitted while HOLD is taken.
    sqlx::raw_sql(&format!(
        "CREATE OR REPLACE FUNCTION test_hold_push() RETURNS trigger LANGUAGE plpgsql AS
             $$ BEGIN PERFORM pg_advisory_xact_lock({HOLD}); RETURN NULL; END $$;
         CREATE OR REPLACE TRIGGER test_hold_push AFTER INSERT ON history FOR EACH ROW
             WHEN (NEW.device_id = '{}') EXECUTE FUNCTION test_hold_push();",
        a.device_id
    ))
    .execute(&s.state.db)
    .await
    .unwrap();
    let mut hold = s.state.db.begin().await.unwrap();
    sqlx::query("SELECT pg_advisory_xact_lock($1)")
        .bind(HOLD)
        .execute(&mut *hold)
        .await
        .unwrap();

    let (first, cursor) = {
        let push_a = push(&s, &a, &["a1", "a2"]);
        let rest = async {
            wait_blocked(&s).await;
            let push_b = push(&s, b, &["b1"]);
            let pull_c = async {
                // Long enough for B's push to commit if nothing holds it back.
                tokio::time::sleep(Duration::from_millis(500)).await;
                let page = pull(&s, c, 0).await;
                hold.commit().await.unwrap();
                page
            };
            tokio::join!(push_b, pull_c).1
        };
        tokio::join!(push_a, rest).1
    };
    let mut got = first;
    got.extend(pull(&s, c, cursor).await.0);
    got.sort();

    sqlx::raw_sql("DROP TRIGGER test_hold_push ON history; DROP FUNCTION test_hold_push();")
        .execute(&s.state.db)
        .await
        .unwrap();
    assert_eq!(got, ["a1", "a2", "b1"]);
}

/// Send `method path` with `body`, hang up while the write waits for a lock, then let it go on:
/// it must still finish and publish its event.
async fn hang_up_mid_write(s: &TestServer, who: &Session, method: &str, path: &str, body: &str) {
    let user: uuid::Uuid = who.user_id.parse().unwrap();
    let mut events = s.state.events.subscribe(user);
    // Every synced row references its user, so its insert waits for this lock.
    let mut hold = s.state.db.begin().await.unwrap();
    sqlx::query("SELECT 1 FROM users WHERE id = $1 FOR UPDATE")
        .bind(user)
        .execute(&mut *hold)
        .await
        .unwrap();
    let mut client = tokio::net::TcpStream::connect(s.addr).await.unwrap();
    let request = format!(
        "{method} {path} HTTP/1.1\r\nHost: x\r\nX-Copper-Instance: {}\r\n\
         Authorization: Bearer {}\r\nContent-Length: {}\r\n\r\n{body}",
        s.key(),
        who.token,
        body.len()
    );
    client.write_all(request.as_bytes()).await.unwrap();
    wait_blocked(s).await;
    drop(client);
    // Give the server time to notice.
    tokio::time::sleep(Duration::from_millis(300)).await;
    hold.commit().await.unwrap();
    let event = tokio::time::timeout(Duration::from_secs(3), events.recv())
        .await
        .unwrap_or_else(|_| panic!("{method} {path}: no event"))
        .unwrap();
    assert!(
        matches!(event, Event::Doc { .. } | Event::History { .. }),
        "{event:?}"
    );
}

#[tokio::test]
async fn a_new_doc_is_announced_after_the_client_hangs_up() {
    let s = start().await;
    let ana = s.signup("ana@example.com", PASSWORD, &new_device()).await;
    let body = r#"{"base_version":0,"payload":"e30="}"#;
    hang_up_mid_write(&s, &ana, "PUT", "/v1/sync/docs/spaces", body).await;
}

#[tokio::test]
async fn doc_overwrites_and_restores_are_announced_after_the_client_hangs_up() {
    let s = start().await;
    let ana = s.signup("ana@example.com", PASSWORD, &new_device()).await;
    for base in 0..2 {
        let r = s
            .authed(Method::PUT, "/v1/sync/docs/spaces", &ana)
            .json(&json!({ "base_version": base, "payload": "e30=" }))
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), 200);
    }
    let restore = "/v1/sync/docs/spaces/revisions/1/restore";
    hang_up_mid_write(&s, &ana, "POST", restore, "").await;
    let body = r#"{"base_version":3,"payload":"e30="}"#;
    hang_up_mid_write(&s, &ana, "PUT", "/v1/sync/docs/spaces", body).await;
}

#[tokio::test]
async fn a_history_push_is_announced_after_the_client_hangs_up() {
    let s = start().await;
    let ana = s.signup("ana@example.com", PASSWORD, &new_device()).await;
    let body = r#"{"entries":[{"url":"https://example.com/"}]}"#;
    hang_up_mid_write(&s, &ana, "POST", "/v1/sync/history", body).await;
}
