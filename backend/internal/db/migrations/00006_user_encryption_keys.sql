-- +goose Up

CREATE TABLE user_keys (
    user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    wrapped_dek BYTEA NOT NULL CHECK (octet_length(wrapped_dek) > 0),
    kms_key_version TEXT NOT NULL DEFAULT '',
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_user_keys_updated_at
    BEFORE UPDATE ON user_keys
    FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

ALTER TABLE user_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE user_keys FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON user_keys
    FOR ALL
    USING (user_id = app_current_user_id())
    WITH CHECK (user_id = app_current_user_id());

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE user_keys TO app_user;

-- Encrypted reflection action payloads exceed 500 characters; Go enforces the 1..500 plaintext rune limit.
ALTER TABLE reflection_actions
    DROP CONSTRAINT IF EXISTS reflection_actions_text_check;

ALTER TABLE reflection_actions
    ADD CONSTRAINT reflection_actions_text_non_empty CHECK (char_length(trim(text)) >= 1);
