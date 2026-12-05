-- +goose Up

CREATE TABLE encrypted_records (
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    record_id UUID NOT NULL,
    version BIGINT NOT NULL CHECK (version >= 1),
    ciphertext BYTEA NOT NULL CHECK (octet_length(ciphertext) BETWEEN 61 AND 262144),
    deleted_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    sync_seq BIGINT NOT NULL,
    PRIMARY KEY (user_id, record_id)
);

CREATE INDEX idx_encrypted_records_user_sync ON encrypted_records (user_id, sync_seq);

CREATE TRIGGER trg_encrypted_records_sync
    BEFORE INSERT OR UPDATE ON encrypted_records
    FOR EACH ROW EXECUTE FUNCTION touch_sync_metadata();

ALTER TABLE encrypted_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE encrypted_records FORCE ROW LEVEL SECURITY;

CREATE POLICY tenant_isolation ON encrypted_records
    FOR ALL
    USING (user_id = app_current_user_id())
    WITH CHECK (user_id = app_current_user_id());

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE encrypted_records TO app_user;

CREATE TABLE encrypted_blobs (
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    blob_id UUID NOT NULL,
    object_key TEXT NOT NULL CHECK (char_length(trim(object_key)) BETWEEN 1 AND 256),
    size_bytes BIGINT NOT NULL CHECK (size_bytes BETWEEN 41 AND 10485760),
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'ready')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, blob_id)
);

CREATE INDEX idx_encrypted_blobs_user_status ON encrypted_blobs (user_id, status, updated_at);

CREATE TRIGGER trg_encrypted_blobs_updated_at
    BEFORE UPDATE ON encrypted_blobs
    FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

ALTER TABLE encrypted_blobs ENABLE ROW LEVEL SECURITY;
ALTER TABLE encrypted_blobs FORCE ROW LEVEL SECURITY;

CREATE POLICY tenant_isolation ON encrypted_blobs
    FOR ALL
    USING (user_id = app_current_user_id())
    WITH CHECK (user_id = app_current_user_id());

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE encrypted_blobs TO app_user;

DROP TABLE IF EXISTS insight_snapshots CASCADE;
DROP TABLE IF EXISTS reflection_actions CASCADE;
DROP TABLE IF EXISTS reflections CASCADE;
DROP TABLE IF EXISTS notes CASCADE;
DROP TABLE IF EXISTS user_book_skills CASCADE;
DROP TABLE IF EXISTS user_focus_skills CASCADE;
DROP TABLE IF EXISTS user_skills CASCADE;
DROP TABLE IF EXISTS user_books CASCADE;
DROP TABLE IF EXISTS user_keys CASCADE;
DROP TABLE IF EXISTS idempotency_keys CASCADE;
DROP FUNCTION IF EXISTS touch_book_sync_from_skills();

ALTER TABLE users
    DROP COLUMN IF EXISTS display_name,
    DROP COLUMN IF EXISTS role_headline,
    DROP COLUMN IF EXISTS bio,
    DROP COLUMN IF EXISTS avatar_gcs_key;

ALTER TABLE user_identities
    DROP COLUMN IF EXISTS email;
