//! Cloud-wide intelligence keys: one Jev (`TypeSafe`) key and one LLM router (`LiteLLM`) key
//! set by the instance admin and handed to every signed-in Copper by `GET /v1/intelligence`,
//! plus the org-wide agent tool-call round budget (`agent.max_turns`), which is served
//! regardless of key sharing.
//!
//! Storage (`intelligence_settings`, singleton row): a random 32-byte data key wrapped by the
//! KEK, each API key AES-256-GCM sealed under it with AAD `intelligence:jev` /
//! `intelligence:router`. Endpoints/model/URL and the agent budget are plaintext. Key material
//! never reaches logs or the admin API (which only sees the last four characters).
//!
//! Writers: the admin API (`/admin/api/intelligence`) and `copper-cloud intelligence …`. Both
//! go through [`apply`] and [`clear`] and write an `admin_audit` row. User reads are audited
//! as `intelligence.read` at most once per user per hour.

use axum::extract::State;
use axum::http::{header, HeaderMap, HeaderValue};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use time::OffsetDateTime;
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::auth::AuthUser;
use crate::crypto::Crypto;
use crate::error::{ApiError, ApiResult};
use crate::state::SharedState;

pub const DEFAULT_JEV_ENDPOINT: &str = "https://api.typesafe.ai/v1/systemone";
pub const DEFAULT_JEV_MODEL: &str = "jev-latest";
// There is deliberately no default router URL: every instance runs its own gateway, so the
// admin must name it explicitly the first time a router key is stored. A stored URL is kept
// across later key rotations (see `merge_router`).

/// Copper's own agent round budget when the org sets none (shown to the admin as a hint).
pub const DEFAULT_AGENT_MAX_TURNS: i32 = 60;
/// Bounds of `agent.max_turns`; nothing outside them is stored or served.
pub const AGENT_MAX_TURNS_RANGE: std::ops::RangeInclusive<i32> = 1..=500;

const AAD_JEV: &[u8] = b"intelligence:jev";
const AAD_JEV_OVERRIDE: &[u8] = b"intelligence:jev_override";
const AAD_ROUTER: &[u8] = b"intelligence:router";
const AAD_TELEMETRY: &[u8] = b"intelligence:telemetry";
const MAX_KEY_LEN: usize = 4096;
const MAX_URL_LEN: usize = 2048;
const MAX_MODEL_LEN: usize = 200;
const MAX_VERSION_LEN: usize = 64;
const MAX_EMAILS: usize = 500;

/// Who changed the settings (audit + `updated_by`).
#[derive(Clone, Debug)]
pub enum Actor {
    Admin { id: Uuid, email: String },
    Cli,
}

impl Actor {
    pub(crate) fn label(&self) -> &str {
        match self {
            Self::Admin { email, .. } => email,
            Self::Cli => "cli",
        }
    }

    pub(crate) fn admin_id(&self) -> Option<Uuid> {
        match self {
            Self::Admin { id, .. } => Some(*id),
            Self::Cli => None,
        }
    }

    pub(crate) fn via(&self) -> &'static str {
        match self {
            Self::Admin { .. } => "admin_api",
            Self::Cli => "cli",
        }
    }
}

/// Decrypted Jev settings.
#[derive(Clone, Serialize)]
pub struct Jev {
    pub key: String,
    pub endpoint: String,
    pub model: String,
}

/// Optional staged Jev override: served in place of the primary `jev` block to matching
/// accounts/client versions, with the primary `jev` attached as `fallback` so clients fail
/// back automatically when the staged endpoint errors.
#[derive(Clone)]
pub struct JevOverride {
    pub jev: Jev,
    /// Lowercase emails eligible for the override. Empty = all signed-in accounts.
    pub emails: Vec<String>,
    /// Minimum client version from `User-Agent: Copper/<ver>` (dot-separated integers).
    /// When set, missing/unparseable User-Agent fails closed (receives primary).
    pub min_version: Option<String>,
}

impl std::fmt::Debug for JevOverride {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("JevOverride")
            .field("jev", &self.jev)
            .field("emails", &self.emails)
            .field("min_version", &self.min_version)
            .finish()
    }
}

impl JevOverride {
    /// Whether this override applies to `email` and `client_version`.
    pub fn matches(&self, email: &str, client_version: Option<&str>) -> bool {
        if !self.emails.is_empty() {
            let needle = email.trim().to_ascii_lowercase();
            if !self.emails.iter().any(|e| e == &needle) {
                return false;
            }
        }
        if let Some(min) = self.min_version.as_deref() {
            let Some(actual) = client_version else {
                return false;
            };
            if !version_at_least(actual, min) {
                return false;
            }
        }
        true
    }
}

/// Extract the version token from `User-Agent: Copper/<ver>` (ignoring trailing comments
/// like `(Linux)`).
pub fn parse_client_version(headers: &HeaderMap) -> Option<String> {
    let raw = headers.get(header::USER_AGENT)?.to_str().ok()?.trim();
    let rest = raw
        .strip_prefix("Copper/")
        .or_else(|| raw.strip_prefix("copper/"))?;
    let token = rest.split_whitespace().next()?.trim();
    if token.is_empty() || token.len() > MAX_VERSION_LEN {
        return None;
    }
    parse_version_parts(token)?;
    Some(token.to_owned())
}

fn parse_version_parts(v: &str) -> Option<Vec<u64>> {
    let v = v.trim();
    if v.is_empty() || v.len() > MAX_VERSION_LEN {
        return None;
    }
    let parts: Option<Vec<u64>> = v.split('.').map(|p| p.parse::<u64>().ok()).collect();
    parts.filter(|p| !p.is_empty())
}

/// Numeric dot-component version comparison (`1.0.20261209.138 >= 1.0.20261209.137`).
pub fn version_at_least(actual: &str, minimum: &str) -> bool {
    let (Some(a), Some(m)) = (parse_version_parts(actual), parse_version_parts(minimum)) else {
        return false;
    };
    let len = a.len().max(m.len());
    for i in 0..len {
        let av = a.get(i).copied().unwrap_or(0);
        let mv = m.get(i).copied().unwrap_or(0);
        match av.cmp(&mv) {
            std::cmp::Ordering::Greater => return true,
            std::cmp::Ordering::Less => return false,
            std::cmp::Ordering::Equal => {}
        }
    }
    true
}

/// Decrypted router settings.
#[derive(Clone, Serialize)]
pub struct RouterKey {
    pub key: String,
    pub url: String,
}

/// Optional explicit Agent Telemetry collector settings delivered on `GET /v1/intelligence`.
/// Clients only POST remote telemetry when an explicit collector is configured (never derived
/// from `jev.endpoint`).
#[derive(Clone, Serialize)]
pub struct Telemetry {
    pub endpoint: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
}

impl std::fmt::Debug for Telemetry {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Telemetry")
            .field("endpoint", &self.endpoint)
            .field("key", &self.key.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

impl Drop for Telemetry {
    fn drop(&mut self) {
        if let Some(k) = self.key.as_mut() {
            zeroize::Zeroize::zeroize(k);
        }
    }
}

impl std::fmt::Debug for Jev {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Jev")
            .field("key", &"<redacted>")
            .field("endpoint", &self.endpoint)
            .field("model", &self.model)
            .finish()
    }
}

impl std::fmt::Debug for RouterKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RouterKey")
            .field("key", &"<redacted>")
            .field("url", &self.url)
            .finish()
    }
}

impl Drop for Jev {
    fn drop(&mut self) {
        zeroize::Zeroize::zeroize(&mut self.key);
    }
}

impl Drop for RouterKey {
    fn drop(&mut self) {
        zeroize::Zeroize::zeroize(&mut self.key);
    }
}

/// The stored settings, decrypted.
#[derive(Debug, Default)]
pub struct Settings {
    pub jev: Option<Jev>,
    pub jev_override: Option<JevOverride>,
    pub router: Option<RouterKey>,
    pub telemetry: Option<Telemetry>,
    pub enabled: bool,
    /// Org-wide agent tool-call rounds per question (`None` = each Copper's own setting).
    /// Not a key: independent of `enabled`.
    pub agent_max_turns: Option<i32>,
    pub updated_at: Option<OffsetDateTime>,
    pub updated_by: Option<String>,
}

impl Settings {
    /// No keys stored (no row, or a row with all key blocks cleared). The agent budget does
    /// not count: it is not a key and is served either way.
    pub fn is_empty(&self) -> bool {
        self.jev.is_none()
            && self.jev_override.is_none()
            && self.router.is_none()
            && self.telemetry.is_none()
    }

    /// `{"max_turns": N}`, or `null` when the org sets no budget.
    fn agent_view(&self) -> Value {
        self.agent_max_turns
            .map_or(Value::Null, |n| json!({ "max_turns": n }))
    }

    /// The `GET /v1/intelligence` body for the default/unmatched view (tests & backwards compat).
    pub fn user_view(&self) -> Value {
        self.user_view_for("", None)
    }

    /// The `GET /v1/intelligence` body tailored to `(email, client_version)`.
    /// When `jev_override` matches, it is served as `jev` and the primary `jev` (if set)
    /// is attached as `jev.fallback` so updated Coppers fail back automatically on error.
    pub fn user_view_for(&self, email: &str, client_version: Option<&str>) -> Value {
        if !self.enabled || self.is_empty() {
            return json!({
                "jev": null,
                "router": null,
                "updated_at": null,
                "agent": self.agent_view(),
            });
        }
        let jev_val = match (&self.jev_override, &self.jev) {
            (Some(ov), primary) if ov.matches(email, client_version) => {
                let mut obj = serde_json::Map::new();
                obj.insert("key".into(), json!(ov.jev.key));
                obj.insert("endpoint".into(), json!(ov.jev.endpoint));
                obj.insert("model".into(), json!(ov.jev.model));
                if let Some(fb) = primary {
                    obj.insert(
                        "fallback".into(),
                        json!({
                            "key": fb.key,
                            "endpoint": fb.endpoint,
                            "model": fb.model,
                        }),
                    );
                }
                Value::Object(obj)
            }
            (_, Some(primary)) => json!(primary),
            _ => Value::Null,
        };
        let mut body = json!({
            "jev": jev_val,
            "router": self.router,
            "updated_at": self.updated_at.map(rfc3339),
            "agent": self.agent_view(),
        });
        if let Some(tel) = &self.telemetry {
            body["telemetry"] = json!(tel);
        }
        body
    }

    /// The admin view: never the keys, only their last four characters.
    pub fn masked_view(&self) -> Value {
        json!({
            "enabled": self.enabled,
            "jev": self.jev.as_ref().map(|j| json!({
                "key_last4": last4(&j.key),
                "endpoint": j.endpoint,
                "model": j.model,
            })),
            "jev_override": self.jev_override.as_ref().map(|o| json!({
                "key_last4": last4(&o.jev.key),
                "endpoint": o.jev.endpoint,
                "model": o.jev.model,
                "emails": o.emails,
                "min_version": o.min_version,
            })),
            "router": self.router.as_ref().map(|r| json!({
                "key_last4": last4(&r.key),
                "url": r.url,
            })),
            "telemetry": self.telemetry.as_ref().map(|t| json!({
                "endpoint": t.endpoint,
                "key_last4": t.key.as_deref().map(last4),
            })),
            "agent": self.agent_view(),
            "updated_at": self.updated_at.map(rfc3339),
            "updated_by": self.updated_by,
            "defaults": {
                "jev_endpoint": DEFAULT_JEV_ENDPOINT,
                "jev_model": DEFAULT_JEV_MODEL,
                "agent_max_turns": DEFAULT_AGENT_MAX_TURNS,
            },
        })
    }
}

/// Last four characters of a key, or `""` for keys too short to reveal any of.
pub fn last4(key: &str) -> String {
    let n = key.chars().count();
    if n < 12 {
        return String::new();
    }
    key.chars().skip(n - 4).collect()
}

fn rfc3339(t: OffsetDateTime) -> String {
    t.format(&time::format_description::well_known::Rfc3339)
        .unwrap_or_default()
}

#[derive(sqlx::FromRow)]
struct Row {
    data_key_wrapped: Vec<u8>,
    jev_key_sealed: Option<Vec<u8>>,
    jev_endpoint: Option<String>,
    jev_model: Option<String>,
    jev_override_key_sealed: Option<Vec<u8>>,
    jev_override_endpoint: Option<String>,
    jev_override_model: Option<String>,
    jev_override_emails: Vec<String>,
    jev_override_min_version: Option<String>,
    router_key_sealed: Option<Vec<u8>>,
    router_url: Option<String>,
    telemetry_endpoint: Option<String>,
    telemetry_key_sealed: Option<Vec<u8>>,
    enabled: bool,
    agent_max_turns: Option<i32>,
    updated_at: OffsetDateTime,
    updated_by: Option<String>,
}

const SELECT_SQL: &str = "SELECT data_key_wrapped, jev_key_sealed, jev_endpoint, jev_model,
       jev_override_key_sealed, jev_override_endpoint, jev_override_model,
       jev_override_emails, jev_override_min_version,
       router_key_sealed, router_url, telemetry_endpoint, telemetry_key_sealed,
       enabled, agent_max_turns, updated_at, updated_by
FROM intelligence_settings WHERE id = 1";

fn open_key(data_key: &[u8; 32], aad: &[u8], sealed: &[u8]) -> ApiResult<String> {
    let plain = Zeroizing::new(Crypto::open(data_key, aad, sealed)?);
    String::from_utf8(plain.to_vec()).map_err(|_| ApiError::internal("stored key is not UTF-8"))
}

fn decode(crypto: &Crypto, row: Option<Row>) -> ApiResult<Settings> {
    let Some(r) = row else {
        return Ok(Settings {
            enabled: true,
            ..Settings::default()
        });
    };
    let data_key = Zeroizing::new(crypto.unwrap_key(&r.data_key_wrapped)?);
    let jev = match (r.jev_key_sealed, r.jev_endpoint, r.jev_model) {
        (Some(sealed), Some(endpoint), Some(model)) => Some(Jev {
            key: open_key(&data_key, AAD_JEV, &sealed)?,
            endpoint,
            model,
        }),
        _ => None,
    };
    let jev_override = match (
        r.jev_override_key_sealed,
        r.jev_override_endpoint,
        r.jev_override_model,
    ) {
        (Some(sealed), Some(endpoint), Some(model)) => Some(JevOverride {
            jev: Jev {
                key: open_key(&data_key, AAD_JEV_OVERRIDE, &sealed)?,
                endpoint,
                model,
            },
            emails: r.jev_override_emails,
            min_version: r.jev_override_min_version,
        }),
        _ => None,
    };
    let router = match (r.router_key_sealed, r.router_url) {
        (Some(sealed), Some(url)) => Some(RouterKey {
            key: open_key(&data_key, AAD_ROUTER, &sealed)?,
            url,
        }),
        _ => None,
    };
    let telemetry = match r.telemetry_endpoint {
        Some(endpoint) => {
            let key = match r.telemetry_key_sealed {
                Some(sealed) => Some(open_key(&data_key, AAD_TELEMETRY, &sealed)?),
                None => None,
            };
            Some(Telemetry { endpoint, key })
        }
        None => None,
    };
    let empty = jev.is_none()
        && jev_override.is_none()
        && router.is_none()
        && telemetry.is_none()
        && r.agent_max_turns.is_none();
    Ok(Settings {
        jev,
        jev_override,
        router,
        telemetry,
        enabled: r.enabled,
        agent_max_turns: r.agent_max_turns,
        updated_at: (!empty).then_some(r.updated_at),
        updated_by: if empty { None } else { r.updated_by },
    })
}

/// Load and decrypt the current settings (defaults when nothing was ever set).
pub async fn load(db: &sqlx::PgPool, crypto: &Crypto) -> ApiResult<Settings> {
    let row: Option<Row> = sqlx::query_as(SELECT_SQL).fetch_optional(db).await?;
    decode(crypto, row)
}

// ---------------------------------------------------------------------------------------------
// Updates

/// A change to one block: leave it alone, clear it, or set (parts of) it.
#[derive(Debug, Default, Clone)]
pub enum Change<T> {
    #[default]
    Keep,
    Clear,
    Set(T),
}

/// New Jev values; `None` fields keep the stored value (or take the default for a new block).
#[derive(Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JevInput {
    pub key: Option<String>,
    pub endpoint: Option<String>,
    pub model: Option<String>,
}

/// Staged Jev override input; `None` fields keep stored values when updating an existing override.
/// Passing `min_version: Some("")` clears the version gate; passing `emails: Some(vec![])`
/// widens the gate to all signed-in accounts.
#[derive(Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct JevOverrideInput {
    pub key: Option<String>,
    pub endpoint: Option<String>,
    pub model: Option<String>,
    pub emails: Option<Vec<String>>,
    pub min_version: Option<String>,
}

impl std::fmt::Debug for JevOverrideInput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("JevOverrideInput")
            .field("key", &self.key.as_ref().map(|_| "<redacted>"))
            .field("endpoint", &self.endpoint)
            .field("model", &self.model)
            .field("emails", &self.emails)
            .field("min_version", &self.min_version)
            .finish()
    }
}

impl Drop for JevOverrideInput {
    fn drop(&mut self) {
        if let Some(k) = self.key.as_mut() {
            zeroize::Zeroize::zeroize(k);
        }
    }
}

/// New router values; `None` fields keep the stored value. There is no default URL: a new
/// router block needs both `key` and `url`.
#[derive(Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RouterInput {
    pub key: Option<String>,
    pub url: Option<String>,
}

/// New agent budget: rounds of tool calls per question, `1..=500`.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AgentInput {
    pub max_turns: i64,
}

/// Optional explicit Agent Telemetry collector input (`endpoint` required for a new block).
#[derive(Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TelemetryInput {
    pub endpoint: Option<String>,
    pub key: Option<String>,
}

impl std::fmt::Debug for TelemetryInput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TelemetryInput")
            .field("endpoint", &self.endpoint)
            .field("key", &self.key.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

impl Drop for TelemetryInput {
    fn drop(&mut self) {
        if let Some(k) = self.key.as_mut() {
            zeroize::Zeroize::zeroize(k);
        }
    }
}

impl std::fmt::Debug for JevInput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("JevInput")
            .field("key", &self.key.as_ref().map(|_| "<redacted>"))
            .field("endpoint", &self.endpoint)
            .field("model", &self.model)
            .finish()
    }
}

impl std::fmt::Debug for RouterInput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RouterInput")
            .field("key", &self.key.as_ref().map(|_| "<redacted>"))
            .field("url", &self.url)
            .finish()
    }
}

impl Drop for JevInput {
    fn drop(&mut self) {
        if let Some(k) = self.key.as_mut() {
            zeroize::Zeroize::zeroize(k);
        }
    }
}

impl Drop for RouterInput {
    fn drop(&mut self) {
        if let Some(k) = self.key.as_mut() {
            zeroize::Zeroize::zeroize(k);
        }
    }
}

/// JSON: a missing field is [`Change::Keep`] (with `#[serde(default)]`), `null` is
/// [`Change::Clear`], an object is [`Change::Set`].
impl<'de, T: Deserialize<'de>> Deserialize<'de> for Change<T> {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        Ok(Option::<T>::deserialize(d)?.map_or(Self::Clear, Self::Set))
    }
}

#[derive(Debug, Default, Clone)]
pub struct Update {
    pub jev: Change<JevInput>,
    pub jev_override: Change<JevOverrideInput>,
    pub router: Change<RouterInput>,
    pub telemetry: Change<TelemetryInput>,
    pub agent: Change<AgentInput>,
    pub enabled: Option<bool>,
}

impl Update {
    pub fn is_noop(&self) -> bool {
        matches!(self.jev, Change::Keep)
            && matches!(self.jev_override, Change::Keep)
            && matches!(self.router, Change::Keep)
            && matches!(self.telemetry, Change::Keep)
            && matches!(self.agent, Change::Keep)
            && self.enabled.is_none()
    }
}

/// Validate an agent round budget: an integer in [`AGENT_MAX_TURNS_RANGE`].
pub fn clean_max_turns(n: i64) -> ApiResult<i32> {
    i32::try_from(n)
        .ok()
        .filter(|n| AGENT_MAX_TURNS_RANGE.contains(n))
        .ok_or_else(|| {
            ApiError::bad_request(format!(
                "agent max_turns must be an integer from {} to {}",
                AGENT_MAX_TURNS_RANGE.start(),
                AGENT_MAX_TURNS_RANGE.end()
            ))
        })
}

/// Validate an API key: trimmed, 8–4096 characters, printable ASCII without spaces.
pub fn clean_key(raw: &str, what: &str) -> ApiResult<String> {
    let key = raw.trim();
    if key.len() < 8 || key.len() > MAX_KEY_LEN {
        return Err(ApiError::bad_request(format!(
            "{what} must be 8-{MAX_KEY_LEN} characters"
        )));
    }
    if !key.bytes().all(|b| b.is_ascii_graphic()) {
        return Err(ApiError::bad_request(format!(
            "{what} must be printable ASCII without spaces"
        )));
    }
    Ok(key.to_owned())
}

/// Validate an `http(s)://` URL (no spaces, ≤ 2048 chars); a trailing `/` is dropped.
pub fn clean_url(raw: &str, what: &str) -> ApiResult<String> {
    let url = raw.trim().trim_end_matches('/');
    let rest = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"));
    let ok = url.len() <= MAX_URL_LEN
        && rest.is_some_and(|r| !r.is_empty() && !r.starts_with('/'))
        && url.bytes().all(|b| b.is_ascii_graphic());
    if ok {
        Ok(url.to_owned())
    } else {
        Err(ApiError::bad_request(format!(
            "{what} must be an http(s):// URL"
        )))
    }
}

fn clean_model(raw: &str) -> ApiResult<String> {
    let m = raw.trim();
    if m.is_empty() || m.len() > MAX_MODEL_LEN || m.chars().any(char::is_control) {
        return Err(ApiError::bad_request(format!(
            "jev model must be 1-{MAX_MODEL_LEN} characters"
        )));
    }
    Ok(m.to_owned())
}

fn merge_jev(current: Option<&Jev>, input: &JevInput) -> ApiResult<Jev> {
    let key = match (&input.key, current) {
        (Some(k), _) => clean_key(k, "jev key")?,
        (None, Some(c)) => c.key.clone(),
        (None, None) => return Err(ApiError::bad_request("jev key is required")),
    };
    let endpoint = match (&input.endpoint, current) {
        (Some(u), _) if !u.trim().is_empty() => clean_url(u, "jev endpoint")?,
        (_, Some(c)) => c.endpoint.clone(),
        _ => DEFAULT_JEV_ENDPOINT.to_owned(),
    };
    let model = match (&input.model, current) {
        (Some(m), _) if !m.trim().is_empty() => clean_model(m)?,
        (_, Some(c)) => c.model.clone(),
        _ => DEFAULT_JEV_MODEL.to_owned(),
    };
    Ok(Jev {
        key,
        endpoint,
        model,
    })
}

fn clean_emails(raw: &[String]) -> ApiResult<Vec<String>> {
    if raw.len() > MAX_EMAILS {
        return Err(ApiError::bad_request(format!(
            "at most {MAX_EMAILS} rollout emails allowed"
        )));
    }
    let mut out = Vec::with_capacity(raw.len());
    for item in raw {
        let e = item.trim().to_ascii_lowercase();
        if e.is_empty() {
            continue;
        }
        if e.len() < 3 || e.len() > 254 || !e.contains('@') || e.chars().any(char::is_whitespace) {
            return Err(ApiError::bad_request(format!(
                "invalid rollout email: {item}"
            )));
        }
        if !out.contains(&e) {
            out.push(e);
        }
    }
    out.sort();
    Ok(out)
}

fn clean_min_version(raw: &str) -> ApiResult<Option<String>> {
    let v = raw.trim();
    if v.is_empty() {
        return Ok(None);
    }
    if parse_version_parts(v).is_none() {
        return Err(ApiError::bad_request(
            "min_version must be dot-separated numbers, e.g. 1.0.20261209.138",
        ));
    }
    Ok(Some(v.to_owned()))
}

fn merge_jev_override(
    current: Option<&JevOverride>,
    input: &JevOverrideInput,
) -> ApiResult<JevOverride> {
    let jev = merge_jev(
        current.map(|c| &c.jev),
        &JevInput {
            key: input.key.clone(),
            endpoint: input.endpoint.clone(),
            model: input.model.clone(),
        },
    )?;
    let emails = match (&input.emails, current) {
        (Some(list), _) => clean_emails(list)?,
        (None, Some(c)) => c.emails.clone(),
        (None, None) => Vec::new(),
    };
    let min_version = match (&input.min_version, current) {
        (Some(v), _) => clean_min_version(v)?,
        (None, Some(c)) => c.min_version.clone(),
        (None, None) => None,
    };
    Ok(JevOverride {
        jev,
        emails,
        min_version,
    })
}

fn merge_router(current: Option<&RouterKey>, input: &RouterInput) -> ApiResult<RouterKey> {
    let key = match (&input.key, current) {
        (Some(k), _) => clean_key(k, "router key")?,
        (None, Some(c)) => c.key.clone(),
        (None, None) => return Err(ApiError::bad_request("router key is required")),
    };
    let url = match (&input.url, current) {
        (Some(u), _) if !u.trim().is_empty() => clean_url(u, "router url")?,
        (_, Some(c)) => c.url.clone(),
        _ => {
            return Err(ApiError::bad_request(
                "router url is required (the base URL of your OpenAI-compatible gateway)",
            ))
        }
    };
    Ok(RouterKey { key, url })
}

fn merge_telemetry(current: Option<&Telemetry>, input: &TelemetryInput) -> ApiResult<Telemetry> {
    let endpoint = match (&input.endpoint, current) {
        (Some(u), _) if !u.trim().is_empty() => clean_url(u, "telemetry endpoint")?,
        (_, Some(c)) => c.endpoint.clone(),
        _ => return Err(ApiError::bad_request("telemetry endpoint is required")),
    };
    let key = match (&input.key, current) {
        (Some(k), _) if k.trim().is_empty() => None,
        (Some(k), _) => Some(clean_key(k, "telemetry key")?),
        (None, Some(c)) => c.key.clone(),
        (None, None) => None,
    };
    Ok(Telemetry { endpoint, key })
}

/// Apply `update` (one transaction, row-locked) and audit it. Returns the new settings.
#[allow(clippy::too_many_lines)]
pub async fn apply(
    db: &sqlx::PgPool,
    crypto: &Crypto,
    actor: &Actor,
    update: &Update,
) -> ApiResult<Settings> {
    let mut tx = db.begin().await?;
    let row: Option<Row> = sqlx::query_as(&format!("{SELECT_SQL} FOR UPDATE"))
        .fetch_optional(&mut *tx)
        .await?;
    let existed = row.is_some();
    let wrapped_existing = row.as_ref().map(|r| r.data_key_wrapped.clone());
    let current = decode(crypto, row)?;

    let mut changed = serde_json::Map::new();
    let jev = match &update.jev {
        Change::Keep => current.jev.clone(),
        Change::Clear => {
            changed.insert("jev".into(), Value::Null);
            None
        }
        Change::Set(input) => {
            let j = merge_jev(current.jev.as_ref(), input)?;
            changed.insert(
                "jev".into(),
                json!({
                    "key_changed": input.key.is_some(),
                    "key_last4": last4(&j.key),
                    "endpoint": j.endpoint,
                    "model": j.model,
                }),
            );
            Some(j)
        }
    };
    let jev_override = match &update.jev_override {
        Change::Keep => current.jev_override.clone(),
        Change::Clear => {
            changed.insert("jev_override".into(), Value::Null);
            None
        }
        Change::Set(input) => {
            let o = merge_jev_override(current.jev_override.as_ref(), input)?;
            changed.insert(
                "jev_override".into(),
                json!({
                    "key_changed": input.key.is_some(),
                    "key_last4": last4(&o.jev.key),
                    "endpoint": o.jev.endpoint,
                    "model": o.jev.model,
                    "emails": o.emails,
                    "min_version": o.min_version,
                }),
            );
            Some(o)
        }
    };
    let router = match &update.router {
        Change::Keep => current.router.clone(),
        Change::Clear => {
            changed.insert("router".into(), Value::Null);
            None
        }
        Change::Set(input) => {
            let r = merge_router(current.router.as_ref(), input)?;
            changed.insert(
                "router".into(),
                json!({
                    "key_changed": input.key.is_some(),
                    "key_last4": last4(&r.key),
                    "url": r.url,
                }),
            );
            Some(r)
        }
    };
    let telemetry = match &update.telemetry {
        Change::Keep => current.telemetry.clone(),
        Change::Clear => {
            changed.insert("telemetry".into(), Value::Null);
            None
        }
        Change::Set(input) => {
            let t = merge_telemetry(current.telemetry.as_ref(), input)?;
            changed.insert(
                "telemetry".into(),
                json!({
                    "endpoint": t.endpoint,
                    "key_changed": input.key.is_some(),
                    "key_last4": t.key.as_deref().map(last4),
                }),
            );
            Some(t)
        }
    };
    let agent_max_turns = match &update.agent {
        Change::Keep => current.agent_max_turns,
        Change::Clear => {
            changed.insert("agent".into(), Value::Null);
            None
        }
        Change::Set(input) => {
            let n = clean_max_turns(input.max_turns)?;
            changed.insert("agent".into(), json!({ "max_turns": n }));
            Some(n)
        }
    };
    let enabled = update.enabled.unwrap_or(current.enabled);
    if let Some(e) = update.enabled {
        changed.insert("enabled".into(), Value::Bool(e));
    }

    // Reuse the row's data key (re-sealing the kept key under it); mint one for a new row.
    let data_key = Zeroizing::new(match &wrapped_existing {
        Some(w) => crypto.unwrap_key(w)?,
        None => Crypto::new_key(),
    });
    let wrapped = wrapped_existing.unwrap_or_else(|| crypto.wrap_key(&data_key));
    let jev_sealed = jev
        .as_ref()
        .map(|j| Crypto::seal(&data_key, AAD_JEV, j.key.as_bytes()));
    let jev_override_sealed = jev_override
        .as_ref()
        .map(|o| Crypto::seal(&data_key, AAD_JEV_OVERRIDE, o.jev.key.as_bytes()));
    let router_sealed = router
        .as_ref()
        .map(|r| Crypto::seal(&data_key, AAD_ROUTER, r.key.as_bytes()));
    let telemetry_sealed = telemetry
        .as_ref()
        .and_then(|t| t.key.as_deref())
        .map(|k| Crypto::seal(&data_key, AAD_TELEMETRY, k.as_bytes()));

    if jev.is_none()
        && jev_override.is_none()
        && router.is_none()
        && telemetry.is_none()
        && agent_max_turns.is_none()
        && enabled
    {
        // Nothing left to store (and sharing is on, the default): drop the row.
        if existed {
            sqlx::query("DELETE FROM intelligence_settings WHERE id = 1")
                .execute(&mut *tx)
                .await?;
        }
    } else {
        let empty_emails: &[String] = &[];
        sqlx::query(
            "INSERT INTO intelligence_settings (id, data_key_wrapped, jev_key_sealed, jev_endpoint,
                 jev_model, jev_override_key_sealed, jev_override_endpoint, jev_override_model,
                 jev_override_emails, jev_override_min_version,
                 router_key_sealed, router_url, telemetry_endpoint, telemetry_key_sealed,
                 enabled, agent_max_turns, updated_at, updated_by)
             VALUES (1, $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, now(), $16)
             ON CONFLICT (id) DO UPDATE SET
                 data_key_wrapped = EXCLUDED.data_key_wrapped,
                 jev_key_sealed = EXCLUDED.jev_key_sealed,
                 jev_endpoint = EXCLUDED.jev_endpoint,
                 jev_model = EXCLUDED.jev_model,
                 jev_override_key_sealed = EXCLUDED.jev_override_key_sealed,
                 jev_override_endpoint = EXCLUDED.jev_override_endpoint,
                 jev_override_model = EXCLUDED.jev_override_model,
                 jev_override_emails = EXCLUDED.jev_override_emails,
                 jev_override_min_version = EXCLUDED.jev_override_min_version,
                 router_key_sealed = EXCLUDED.router_key_sealed,
                 router_url = EXCLUDED.router_url,
                 telemetry_endpoint = EXCLUDED.telemetry_endpoint,
                 telemetry_key_sealed = EXCLUDED.telemetry_key_sealed,
                 enabled = EXCLUDED.enabled,
                 agent_max_turns = EXCLUDED.agent_max_turns,
                 updated_at = now(),
                 updated_by = EXCLUDED.updated_by",
        )
        .bind(&wrapped)
        .bind(jev_sealed)
        .bind(jev.as_ref().map(|j| j.endpoint.as_str()))
        .bind(jev.as_ref().map(|j| j.model.as_str()))
        .bind(jev_override_sealed)
        .bind(jev_override.as_ref().map(|o| o.jev.endpoint.as_str()))
        .bind(jev_override.as_ref().map(|o| o.jev.model.as_str()))
        .bind(
            jev_override
                .as_ref()
                .map_or(empty_emails, |o| o.emails.as_slice()),
        )
        .bind(jev_override.as_ref().and_then(|o| o.min_version.as_deref()))
        .bind(router_sealed)
        .bind(router.as_ref().map(|r| r.url.as_str()))
        .bind(telemetry.as_ref().map(|t| t.endpoint.as_str()))
        .bind(telemetry_sealed)
        .bind(enabled)
        .bind(agent_max_turns)
        .bind(actor.label())
        .execute(&mut *tx)
        .await?;
    }
    if !changed.is_empty() {
        changed.insert("via".into(), Value::from(actor.via()));
        audit(
            &mut *tx,
            actor.admin_id(),
            "intelligence.update",
            "intelligence",
            Some(Value::Object(changed)),
        )
        .await?;
    }
    tx.commit().await?;
    tracing::info!(via = actor.via(), "intelligence settings updated");
    load(db, crypto).await
}

/// Remove every stored key (and reset sharing to on). The org agent budget is not a key and
/// stays (clear it with an [`Update`]). Returns whether anything was removed or reset.
pub async fn clear(db: &sqlx::PgPool, actor: &Actor) -> ApiResult<bool> {
    let mut tx = db.begin().await?;
    let mut removed =
        sqlx::query("DELETE FROM intelligence_settings WHERE id = 1 AND agent_max_turns IS NULL")
            .execute(&mut *tx)
            .await?
            .rows_affected()
            > 0;
    if !removed {
        removed = sqlx::query(
            "UPDATE intelligence_settings SET jev_key_sealed = NULL, jev_endpoint = NULL,
                 jev_model = NULL, jev_override_key_sealed = NULL, jev_override_endpoint = NULL,
                 jev_override_model = NULL, jev_override_emails = '{}',
                 jev_override_min_version = NULL,
                 router_key_sealed = NULL, router_url = NULL,
                 telemetry_endpoint = NULL, telemetry_key_sealed = NULL, enabled = true,
                 updated_at = now(), updated_by = $1
             WHERE id = 1
               AND (jev_key_sealed IS NOT NULL OR jev_override_key_sealed IS NOT NULL
                    OR router_key_sealed IS NOT NULL OR telemetry_endpoint IS NOT NULL
                    OR NOT enabled)",
        )
        .bind(actor.label())
        .execute(&mut *tx)
        .await?
        .rows_affected()
            > 0;
    }
    if removed {
        audit(
            &mut *tx,
            actor.admin_id(),
            "intelligence.clear",
            "intelligence",
            Some(json!({ "via": actor.via() })),
        )
        .await?;
    }
    tx.commit().await?;
    if removed {
        tracing::info!(via = actor.via(), "intelligence settings cleared");
    }
    Ok(removed)
}

async fn audit<'e, E: sqlx::PgExecutor<'e>>(
    db: E,
    admin_id: Option<Uuid>,
    action: &str,
    target: &str,
    detail: Option<Value>,
) -> ApiResult<()> {
    sqlx::query(
        "INSERT INTO admin_audit (admin_id, action, target, detail) VALUES ($1, $2, $3, $4)",
    )
    .bind(admin_id)
    .bind(action)
    .bind(target)
    .bind(detail)
    .execute(db)
    .await?;
    Ok(())
}

// ---------------------------------------------------------------------------------------------
// `GET /v1/intelligence`

pub(crate) fn routes() -> Router<SharedState> {
    Router::new().route("/intelligence", get(get_intelligence))
}

async fn get_intelligence(
    State(state): State<SharedState>,
    user: AuthUser,
    headers: HeaderMap,
) -> ApiResult<Response> {
    let settings = load(&state.db, &state.crypto).await?;
    let client_version = parse_client_version(&headers);
    let override_matched = settings.enabled
        && settings
            .jev_override
            .as_ref()
            .is_some_and(|ov| ov.matches(&user.email, client_version.as_deref()));
    let served = settings.enabled && !settings.is_empty();
    if served {
        // Audit at most once per user per hour (Coppers fetch at launch and on refresh).
        sqlx::query(
            "INSERT INTO admin_audit (admin_id, action, target, detail)
             SELECT NULL, 'intelligence.read', $1, $2
             WHERE NOT EXISTS (
                 SELECT 1 FROM admin_audit
                 WHERE action = 'intelligence.read' AND target = $1
                   AND at > now() - interval '1 hour')",
        )
        .bind(user.user_id.to_string())
        .bind(json!({
            "email": user.email,
            "device_id": user.device_id,
            "jev": settings.jev.is_some() || override_matched,
            "jev_override": override_matched,
            "client_version": client_version,
            "router": settings.router.is_some(),
        }))
        .execute(&state.db)
        .await?;
        metrics::counter!("intelligence_reads_total").increment(1);
    }
    tracing::info!(
        served,
        jev_override = override_matched,
        client_version = client_version.as_deref().unwrap_or(""),
        agent_max_turns = settings.agent_max_turns,
        "intelligence keys requested"
    );
    let mut resp =
        Json(settings.user_view_for(&user.email, client_version.as_deref())).into_response();
    resp.headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    Ok(resp)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn masking() {
        assert_eq!(last4("sk-1234567890abcd"), "abcd");
        assert_eq!(last4("short-key"), "");
    }

    #[test]
    fn validation() {
        assert!(clean_key("  sk-12345678  ", "k").is_ok());
        assert!(clean_key("short", "k").is_err());
        assert!(clean_key("sk 12345678", "k").is_err());
        assert_eq!(
            clean_url("https://llm.example.com/", "u").unwrap(),
            "https://llm.example.com"
        );
        assert!(clean_url("ftp://x", "u").is_err());
        assert!(clean_url("https://", "u").is_err());
        assert!(clean_url("https:///path", "u").is_err());
        assert!(clean_url("https://a b", "u").is_err());
        assert_eq!(clean_max_turns(1).unwrap(), 1);
        assert_eq!(clean_max_turns(500).unwrap(), 500);
        for bad in [0, -1, 501, i64::from(i32::MAX) + 1, i64::MIN] {
            assert_eq!(clean_max_turns(bad).unwrap_err().status(), 400, "{bad}");
        }
    }

    #[test]
    fn router_url_is_required_for_a_new_block_and_kept_after() {
        let input = |key: Option<&str>, url: Option<&str>| RouterInput {
            key: key.map(str::to_owned),
            url: url.map(str::to_owned),
        };
        // New block: no built-in default URL.
        for url in [None, Some(""), Some("   ")] {
            let Err(err) = merge_router(None, &input(Some("sk-router-0123456789"), url)) else {
                panic!("a new router block needs a URL");
            };
            assert_eq!(err.status(), 400);
        }
        let r = merge_router(
            None,
            &input(
                Some("sk-router-0123456789"),
                Some("https://llm.example.com/"),
            ),
        )
        .unwrap();
        assert_eq!(r.url, "https://llm.example.com");
        // Existing block: a key rotation (or blank URL) keeps the configured URL.
        let current = RouterKey {
            key: "sk-router-0123456789".into(),
            url: "https://gateway.example.net".into(),
        };
        for url in [None, Some("")] {
            let r =
                merge_router(Some(&current), &input(Some("sk-router-rotated-9876"), url)).unwrap();
            assert_eq!(r.url, "https://gateway.example.net");
            assert_eq!(r.key, "sk-router-rotated-9876");
        }
        // The admin view advertises no router default.
        let masked = Settings::default().masked_view();
        assert!(masked["defaults"].get("router_url").is_none(), "{masked}");
    }

    #[test]
    fn agent_input_json() {
        let ok: Change<AgentInput> = serde_json::from_value(json!({ "max_turns": 100 })).unwrap();
        assert!(matches!(ok, Change::Set(AgentInput { max_turns: 100 })));
        let clear: Change<AgentInput> = serde_json::from_value(Value::Null).unwrap();
        assert!(matches!(clear, Change::Clear));
        for bad in [
            json!({ "max_turns": 1.5 }),
            json!({ "max_turns": "100" }),
            json!({}),
            json!({ "max_turns": 10, "extra": 1 }),
            json!(100),
        ] {
            assert!(
                serde_json::from_value::<Change<AgentInput>>(bad.clone()).is_err(),
                "{bad}"
            );
        }
        let u = Update {
            agent: Change::Clear,
            ..Update::default()
        };
        assert!(!u.is_noop());
        assert!(Update::default().is_noop());
    }

    #[test]
    fn user_view_contract() {
        let empty = Settings {
            enabled: true,
            ..Settings::default()
        };
        assert_eq!(
            empty.user_view(),
            json!({ "jev": null, "router": null, "updated_at": null, "agent": null })
        );
        let s = Settings {
            jev: Some(Jev {
                key: "jev-key-0123456789".into(),
                endpoint: DEFAULT_JEV_ENDPOINT.into(),
                model: DEFAULT_JEV_MODEL.into(),
            }),
            jev_override: None,
            router: None,
            telemetry: None,
            enabled: true,
            agent_max_turns: None,
            updated_at: Some(time::macros::datetime!(2026-10-03 12:00 UTC)),
            updated_by: Some("cli".into()),
        };
        assert_eq!(
            s.user_view(),
            json!({
                "jev": { "key": "jev-key-0123456789", "endpoint": DEFAULT_JEV_ENDPOINT, "model": DEFAULT_JEV_MODEL },
                "router": null,
                "updated_at": "2026-10-03T12:00:00Z",
                "agent": null,
            })
        );
        let masked = s.masked_view().to_string();
        assert!(!masked.contains("jev-key-0123456789"));
        assert!(masked.contains("6789"));
        let off = Settings {
            enabled: false,
            ..s
        };
        assert_eq!(off.user_view()["jev"], Value::Null);
    }

    #[test]
    fn agent_is_served_independently_of_keys() {
        let agent = json!({ "max_turns": 100 });
        // No keys at all: still served (and the keys stay null).
        let only_agent = Settings {
            enabled: true,
            agent_max_turns: Some(100),
            updated_at: Some(time::macros::datetime!(2026-10-06 12:00 UTC)),
            ..Settings::default()
        };
        assert!(only_agent.is_empty(), "is_empty is about keys only");
        assert_eq!(
            only_agent.user_view(),
            json!({ "jev": null, "router": null, "updated_at": null, "agent": agent })
        );
        // Keys stored but sharing off: keys withheld, agent served.
        let off = Settings {
            router: Some(RouterKey {
                key: "sk-router-0123456789".into(),
                url: "https://llm.example.com".into(),
            }),
            enabled: false,
            agent_max_turns: Some(100),
            ..Settings::default()
        };
        assert!(!off.is_empty());
        assert_eq!(
            off.user_view(),
            json!({ "jev": null, "router": null, "updated_at": null, "agent": agent })
        );
        // Sharing on: both.
        let on = Settings {
            enabled: true,
            ..off
        };
        let v = on.user_view();
        assert_eq!(v["agent"], agent);
        assert_eq!(v["router"]["key"], "sk-router-0123456789");
        // Admin view: value + the client default as a hint.
        let masked = on.masked_view();
        assert_eq!(masked["agent"], agent);
        assert_eq!(
            masked["defaults"]["agent_max_turns"],
            DEFAULT_AGENT_MAX_TURNS
        );
        assert_eq!(Settings::default().masked_view()["agent"], Value::Null);
    }

    #[test]
    fn staged_override_gates_by_email_and_version_with_fallback() {
        let primary = Jev {
            key: "ts-primary-0123456789".into(),
            endpoint: DEFAULT_JEV_ENDPOINT.into(),
            model: DEFAULT_JEV_MODEL.into(),
        };
        let staged = JevOverride {
            jev: Jev {
                key: "ov-staged-9876543210".into(),
                endpoint: "https://staged.example/v1/systemone".into(),
                model: "staged-latest".into(),
            },
            emails: vec!["alice@example.com".into()],
            min_version: Some("1.0.20261209.138".into()),
        };
        let s = Settings {
            jev: Some(primary),
            jev_override: Some(staged),
            enabled: true,
            updated_at: Some(time::macros::datetime!(2026-12-09 20:00 UTC)),
            ..Settings::default()
        };

        // Matching email AND version >= min_version gets override + primary as fallback.
        let v = s.user_view_for("ALICE@example.com", Some("1.0.20261209.138"));
        assert_eq!(v["jev"]["endpoint"], "https://staged.example/v1/systemone");
        assert_eq!(v["jev"]["model"], "staged-latest");
        assert_eq!(v["jev"]["fallback"]["endpoint"], DEFAULT_JEV_ENDPOINT);
        assert_eq!(v["jev"]["fallback"]["model"], DEFAULT_JEV_MODEL);
        assert_eq!(v["jev"]["fallback"]["key"], "ts-primary-0123456789");

        // Older version fails closed -> keeps primary without fallback.
        let old = s.user_view_for("alice@example.com", Some("1.0.20261209.137"));
        assert_eq!(old["jev"]["endpoint"], DEFAULT_JEV_ENDPOINT);
        assert!(old["jev"].get("fallback").is_none());

        // Missing User-Agent fails closed -> keeps primary.
        let no_ua = s.user_view_for("alice@example.com", None);
        assert_eq!(no_ua["jev"]["endpoint"], DEFAULT_JEV_ENDPOINT);

        // Other account keeps primary even on newer version.
        let bob = s.user_view_for("bob@example.com", Some("1.0.20261210.140"));
        assert_eq!(bob["jev"]["endpoint"], DEFAULT_JEV_ENDPOINT);

        // Admin view masks override key.
        let masked = s.masked_view().to_string();
        assert!(!masked.contains("ov-staged-9876543210"));
        assert!(masked.contains("3210"));

        // Explicit telemetry collector is delivered and masked properly.
        let with_tel = Settings {
            telemetry: Some(Telemetry {
                endpoint: "https://collector.example/v1/telemetry".into(),
                key: Some("tel-secret-0123456789".into()),
            }),
            ..s
        };
        let tv = with_tel.user_view_for("bob@example.com", Some("1.0.20261209.138"));
        assert_eq!(
            tv["telemetry"]["endpoint"],
            "https://collector.example/v1/telemetry"
        );
        assert_eq!(tv["telemetry"]["key"], "tel-secret-0123456789");
        let tm = with_tel.masked_view().to_string();
        assert!(!tm.contains("tel-secret-0123456789"));
        assert!(tm.contains("6789"));
    }

    #[test]
    fn parses_copper_user_agent_and_compares_versions() {
        let mut h = HeaderMap::new();
        h.insert(
            header::USER_AGENT,
            HeaderValue::from_static("Copper/1.0.20261209.138"),
        );
        assert_eq!(
            parse_client_version(&h).as_deref(),
            Some("1.0.20261209.138")
        );
        h.insert(
            header::USER_AGENT,
            HeaderValue::from_static("Copper/0.8.1 (Linux)"),
        );
        assert_eq!(parse_client_version(&h).as_deref(), Some("0.8.1"));
        h.insert(header::USER_AGENT, HeaderValue::from_static("curl/8.5.0"));
        assert_eq!(parse_client_version(&h), None);

        assert!(version_at_least("1.0.20261209.138", "1.0.20261209.138"));
        assert!(version_at_least("1.0.20261210.139", "1.0.20261209.138"));
        assert!(!version_at_least("1.0.20261209.137", "1.0.20261209.138"));
        assert!(!version_at_least("0.8.1", "1.0.20261209.138"));
    }
}
