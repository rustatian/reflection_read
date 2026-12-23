-- +goose Up

CREATE TABLE usage_reservations (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    operation TEXT NOT NULL CHECK (operation IN (
        'transcribe',
        'reflect',
        'insight',
        'summarize_note',
        'ask_notes',
        'reflect_question',
        'suggest_actions'
    )),
    audio_seconds INTEGER NOT NULL DEFAULT 0 CHECK (audio_seconds >= 0),
    expires_at TIMESTAMPTZ NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_usage_reservations_user_op_exp
    ON usage_reservations (user_id, operation, expires_at);

ALTER TABLE usage_reservations ENABLE ROW LEVEL SECURITY;
ALTER TABLE usage_reservations FORCE ROW LEVEL SECURITY;

CREATE POLICY tenant_isolation ON usage_reservations
    FOR ALL
    USING (user_id = app_current_user_id())
    WITH CHECK (user_id = app_current_user_id());

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE usage_reservations TO app_user;
