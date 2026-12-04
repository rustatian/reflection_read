-- +goose Up

CREATE TABLE user_consent_events (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    consent_type TEXT NOT NULL CHECK (consent_type IN ('ai_processing')),
    action TEXT NOT NULL CHECK (action IN ('granted', 'revoked')),
    consent_version TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_user_consent_events_user_created ON user_consent_events (user_id, created_at DESC);

ALTER TABLE user_consent_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE user_consent_events FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON user_consent_events
    FOR ALL
    USING (user_id = app_current_user_id())
    WITH CHECK (user_id = app_current_user_id());

GRANT SELECT, INSERT, DELETE ON TABLE user_consent_events TO app_user;
