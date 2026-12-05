-- +goose Up
CREATE TABLE user_vaults (
    user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    vault_version SMALLINT NOT NULL CHECK (vault_version >= 1),
    kdf_id TEXT NOT NULL CHECK (char_length(trim(kdf_id)) BETWEEN 1 AND 64),
    recovery_salt BYTEA NOT NULL CHECK (octet_length(recovery_salt) = 32),
    wrapped_master_key BYTEA NOT NULL CHECK (octet_length(wrapped_master_key) BETWEEN 32 AND 512),
    recovery_key_version INTEGER NOT NULL DEFAULT 1 CHECK (recovery_key_version >= 1),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TRIGGER user_vaults_touch_updated_at
    BEFORE UPDATE ON user_vaults
    FOR EACH ROW
    EXECUTE FUNCTION touch_updated_at();

ALTER TABLE user_vaults ENABLE ROW LEVEL SECURITY;
ALTER TABLE user_vaults FORCE ROW LEVEL SECURITY;

CREATE POLICY tenant_isolation ON user_vaults
    FOR ALL
    USING (user_id = app_current_user_id())
    WITH CHECK (user_id = app_current_user_id());

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE user_vaults TO app_user;
