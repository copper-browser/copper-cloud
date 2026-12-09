-- Staged Jev rollout: an optional alternate System One target (`jev_override_*`) handed out
-- on `GET /v1/intelligence` only to accounts/versions matching the rollout gate, while every
-- other account keeps the primary `jev_*` block — and matching clients also receive the primary
-- `jev_*` block as `jev.fallback` so they fail back automatically if the staged endpoint errors.
--
-- Gate rules (when `jev_override_key_sealed` is set):
--   * `jev_override_emails` non-empty -> user's lowercase email must be listed (empty = everyone).
--   * `jev_override_min_version` set  -> `User-Agent: Copper/<ver>` must be >= that version
--     (numeric dot-component compare). Missing/unparseable User-Agent fails closed (gets primary).
--
-- Additive only: existing rows and older clients are unaffected.

ALTER TABLE intelligence_settings
    ADD COLUMN jev_override_key_sealed bytea,
    ADD COLUMN jev_override_endpoint   text,
    ADD COLUMN jev_override_model      text,
    ADD COLUMN jev_override_emails     text[] NOT NULL DEFAULT '{}',
    ADD COLUMN jev_override_min_version text,
    ADD COLUMN telemetry_endpoint      text,
    ADD COLUMN telemetry_key_sealed    bytea,
    ADD CONSTRAINT intelligence_jev_override_complete CHECK (
        (jev_override_key_sealed IS NULL) = (jev_override_endpoint IS NULL)
        AND (jev_override_key_sealed IS NULL) = (jev_override_model IS NULL)
    ),
    ADD CONSTRAINT intelligence_telemetry_key_needs_endpoint CHECK (
        telemetry_key_sealed IS NULL OR telemetry_endpoint IS NOT NULL
    );
