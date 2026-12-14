//! Shared bits of audited admin writes: who made the change ([`Actor`]) and the URL check
//! every admin-configured endpoint goes through ([`clean_url`]).

use uuid::Uuid;

use crate::error::{ApiError, ApiResult};

const MAX_URL_LEN: usize = 2048;

/// Who made a change (audit `admin_id` / `detail.via`, `updated_by`).
#[derive(Clone, Debug)]
pub enum Actor {
    Admin { id: Uuid, email: String },
    Cli,
}

impl Actor {
    /// `updated_by` value: the admin's email, or `cli`.
    pub fn label(&self) -> &str {
        match self {
            Self::Admin { email, .. } => email,
            Self::Cli => "cli",
        }
    }

    /// `admin_audit.admin_id` (NULL for the CLI).
    pub fn admin_id(&self) -> Option<Uuid> {
        match self {
            Self::Admin { id, .. } => Some(*id),
            Self::Cli => None,
        }
    }

    /// `detail.via` in audit rows.
    pub fn via(&self) -> &'static str {
        match self {
            Self::Admin { .. } => "admin_api",
            Self::Cli => "cli",
        }
    }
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_cleaning() {
        assert_eq!(
            clean_url("https://llm.example.com/", "u").unwrap(),
            "https://llm.example.com"
        );
        for bad in ["ftp://x", "https://", "https:///path", "https://a b"] {
            assert!(clean_url(bad, "u").is_err(), "{bad}");
        }
        assert!(clean_url(&format!("https://{}", "a".repeat(MAX_URL_LEN)), "u").is_err());
    }

    #[test]
    fn actor_labels() {
        let id = Uuid::nil();
        let admin = Actor::Admin {
            id,
            email: "a@example.com".into(),
        };
        assert_eq!(
            (admin.label(), admin.admin_id(), admin.via()),
            ("a@example.com", Some(id), "admin_api")
        );
        assert_eq!(
            (Actor::Cli.label(), Actor::Cli.admin_id(), Actor::Cli.via()),
            ("cli", None, "cli")
        );
    }
}
