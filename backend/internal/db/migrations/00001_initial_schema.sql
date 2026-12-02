-- +goose Up

CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE SEQUENCE sync_seq AS BIGINT START WITH 1 INCREMENT BY 1;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION app_current_user_id() RETURNS UUID
LANGUAGE SQL
STABLE
AS $$
    SELECT NULLIF(current_setting('app.current_user_id', true), '')::uuid;
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION touch_updated_at() RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION touch_sync_metadata() RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := now();
    NEW.sync_seq := nextval('sync_seq');
    RETURN NEW;
END;
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION touch_book_sync_from_skills() RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    target_user_id UUID := COALESCE(NEW.user_id, OLD.user_id);
    target_book_id UUID := COALESCE(NEW.user_book_id, OLD.user_book_id);
BEGIN
    UPDATE user_books
    SET updated_at = now()
    WHERE user_id = target_user_id AND id = target_book_id;
    RETURN NULL;
END;
$$;
-- +goose StatementEnd

CREATE TABLE books_catalog (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    isbn13 TEXT UNIQUE,
    isbn10 TEXT,
    title TEXT NOT NULL CHECK (char_length(trim(title)) > 0),
    author TEXT NOT NULL CHECK (char_length(trim(author)) > 0),
    published_year SMALLINT CHECK (published_year IS NULL OR (published_year >= 1000 AND published_year <= 2100)),
    page_count INTEGER CHECK (page_count IS NULL OR page_count >= 1),
    cover_gcs_key TEXT,
    source_cover_url TEXT,
    suggested_skills TEXT[] NOT NULL DEFAULT '{}',
    provider TEXT NOT NULL DEFAULT 'isbndb',
    provider_book_id TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_books_catalog_title_trgm ON books_catalog USING gin (title gin_trgm_ops);
CREATE INDEX idx_books_catalog_author_trgm ON books_catalog USING gin (author gin_trgm_ops);
CREATE INDEX idx_books_catalog_isbn10 ON books_catalog (isbn10) WHERE isbn10 IS NOT NULL;

CREATE TRIGGER trg_books_catalog_updated_at
    BEFORE UPDATE ON books_catalog
    FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE TABLE book_search_cache (
    query_hash TEXT PRIMARY KEY,
    query_text TEXT NOT NULL,
    results JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at TIMESTAMPTZ NOT NULL
);

CREATE INDEX idx_book_search_cache_expires_at ON book_search_cache (expires_at);

CREATE TABLE users (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    display_name TEXT NOT NULL DEFAULT '',
    role_headline TEXT,
    bio TEXT,
    avatar_gcs_key TEXT,
    ai_consent_at TIMESTAMPTZ,
    ai_consent_version TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_users_updated_at
    BEFORE UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE TABLE user_identities (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    provider TEXT NOT NULL CHECK (provider IN ('apple', 'google')),
    provider_sub TEXT NOT NULL,
    email TEXT,
    encrypted_apple_refresh_token BYTEA,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (provider, provider_sub)
);

CREATE INDEX idx_user_identities_user_id ON user_identities (user_id);

CREATE TRIGGER trg_user_identities_updated_at
    BEFORE UPDATE ON user_identities
    FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE TABLE user_sessions (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    family_id UUID NOT NULL,
    refresh_token_hash BYTEA NOT NULL UNIQUE,
    replaced_by_session_id UUID REFERENCES user_sessions(id) ON DELETE SET NULL,
    expires_at TIMESTAMPTZ NOT NULL,
    revoked_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_user_sessions_user_id ON user_sessions (user_id);
CREATE INDEX idx_user_sessions_family_id ON user_sessions (family_id);

CREATE TABLE user_books (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    catalog_book_id UUID REFERENCES books_catalog(id) ON DELETE SET NULL,
    title TEXT NOT NULL CHECK (char_length(trim(title)) > 0),
    author TEXT NOT NULL CHECK (char_length(trim(author)) > 0),
    published_year SMALLINT CHECK (published_year IS NULL OR (published_year >= 1000 AND published_year <= 2100)),
    page_count INTEGER CHECK (page_count IS NULL OR page_count >= 1),
    current_page INTEGER NOT NULL DEFAULT 0 CHECK (current_page >= 0),
    status TEXT NOT NULL DEFAULT 'reading' CHECK (status IN ('reading', 'read', 'want_to_read')),
    custom_cover_gcs_key TEXT,
    started_at TIMESTAMPTZ,
    finished_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    sync_seq BIGINT NOT NULL,
    UNIQUE (user_id, id)
);

CREATE INDEX idx_user_books_user_sync ON user_books (user_id, sync_seq);
CREATE INDEX idx_user_books_user_status ON user_books (user_id, status) WHERE deleted_at IS NULL;
CREATE INDEX idx_user_books_user_finished ON user_books (user_id, finished_at DESC) WHERE deleted_at IS NULL AND finished_at IS NOT NULL;

CREATE TRIGGER trg_user_books_sync
    BEFORE INSERT OR UPDATE ON user_books
    FOR EACH ROW EXECUTE FUNCTION touch_sync_metadata();

CREATE TABLE user_skills (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    name TEXT NOT NULL CHECK (char_length(trim(name)) BETWEEN 1 AND 60),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    sync_seq BIGINT NOT NULL,
    UNIQUE (user_id, id)
);

CREATE UNIQUE INDEX uq_user_skills_user_lower_name ON user_skills (user_id, lower(name)) WHERE deleted_at IS NULL;
CREATE INDEX idx_user_skills_user_sync ON user_skills (user_id, sync_seq);

CREATE TRIGGER trg_user_skills_sync
    BEFORE INSERT OR UPDATE ON user_skills
    FOR EACH ROW EXECUTE FUNCTION touch_sync_metadata();

CREATE TABLE user_book_skills (
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    user_book_id UUID NOT NULL,
    user_skill_id UUID NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (user_book_id, user_skill_id),
    FOREIGN KEY (user_id, user_book_id) REFERENCES user_books(user_id, id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, user_skill_id) REFERENCES user_skills(user_id, id) ON DELETE CASCADE
);

CREATE INDEX idx_user_book_skills_user_skill ON user_book_skills (user_id, user_skill_id);

CREATE TRIGGER trg_user_book_skills_touch_book
    AFTER INSERT OR DELETE ON user_book_skills
    FOR EACH ROW EXECUTE FUNCTION touch_book_sync_from_skills();

CREATE TABLE user_focus_skills (
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    user_skill_id UUID NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, user_skill_id),
    FOREIGN KEY (user_id, user_skill_id) REFERENCES user_skills(user_id, id) ON DELETE CASCADE
);

CREATE TABLE notes (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    user_book_id UUID NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('text', 'voice')),
    content TEXT NOT NULL DEFAULT '',
    audio_gcs_key TEXT,
    audio_duration_sec INTEGER CHECK (audio_duration_sec IS NULL OR (audio_duration_sec >= 1 AND audio_duration_sec <= 300)),
    audio_size_bytes INTEGER CHECK (audio_size_bytes IS NULL OR (audio_size_bytes >= 1 AND audio_size_bytes <= 2097152)),
    waveform_peaks REAL[],
    transcription_status TEXT CHECK (transcription_status IS NULL OR transcription_status IN ('pending_upload', 'processing', 'ready', 'failed')),
    transcription_error TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    sync_seq BIGINT NOT NULL,
    FOREIGN KEY (user_id, user_book_id) REFERENCES user_books(user_id, id) ON DELETE CASCADE
);

CREATE INDEX idx_notes_user_sync ON notes (user_id, sync_seq);
CREATE INDEX idx_notes_book_created ON notes (user_id, user_book_id, created_at DESC) WHERE deleted_at IS NULL;

CREATE TRIGGER trg_notes_sync
    BEFORE INSERT OR UPDATE ON notes
    FOR EACH ROW EXECUTE FUNCTION touch_sync_metadata();

CREATE TABLE reflections (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    user_book_id UUID NOT NULL,
    version INTEGER NOT NULL CHECK (version >= 1),
    status TEXT NOT NULL CHECK (status IN ('queued', 'processing', 'ready', 'failed')),
    sections JSONB NOT NULL DEFAULT '{}'::jsonb,
    summary_short TEXT,
    source_notes_watermark BIGINT NOT NULL DEFAULT 0 CHECK (source_notes_watermark >= 0),
    generated_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    sync_seq BIGINT NOT NULL,
    UNIQUE (user_id, id),
    UNIQUE (user_book_id, version),
    FOREIGN KEY (user_id, user_book_id) REFERENCES user_books(user_id, id) ON DELETE CASCADE
);

CREATE INDEX idx_reflections_user_sync ON reflections (user_id, sync_seq);
CREATE INDEX idx_reflections_book_latest ON reflections (user_id, user_book_id, version DESC) WHERE deleted_at IS NULL;

CREATE TRIGGER trg_reflections_sync
    BEFORE INSERT OR UPDATE ON reflections
    FOR EACH ROW EXECUTE FUNCTION touch_sync_metadata();

CREATE TABLE reflection_actions (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    user_book_id UUID NOT NULL,
    reflection_id UUID,
    text TEXT NOT NULL CHECK (char_length(trim(text)) BETWEEN 1 AND 500),
    is_completed BOOLEAN NOT NULL DEFAULT false,
    completed_at TIMESTAMPTZ,
    is_user_edited BOOLEAN NOT NULL DEFAULT false,
    sort_order INTEGER NOT NULL DEFAULT 0 CHECK (sort_order >= 0),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    sync_seq BIGINT NOT NULL,
    FOREIGN KEY (user_id, user_book_id) REFERENCES user_books(user_id, id) ON DELETE CASCADE,
    FOREIGN KEY (user_id, reflection_id) REFERENCES reflections(user_id, id) ON DELETE SET NULL (reflection_id)
);

CREATE INDEX idx_reflection_actions_user_sync ON reflection_actions (user_id, sync_seq);
CREATE INDEX idx_reflection_actions_book ON reflection_actions (user_id, user_book_id, sort_order, created_at) WHERE deleted_at IS NULL;
CREATE INDEX idx_reflection_actions_completed ON reflection_actions (user_id, completed_at DESC) WHERE deleted_at IS NULL AND is_completed = true;

CREATE TRIGGER trg_reflection_actions_sync
    BEFORE INSERT OR UPDATE ON reflection_actions
    FOR EACH ROW EXECUTE FUNCTION touch_sync_metadata();

CREATE TABLE insight_snapshots (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    period TEXT NOT NULL CHECK (period IN ('3m', 'year', 'all')),
    status TEXT NOT NULL CHECK (status IN ('queued', 'processing', 'ready', 'insufficient_data', 'failed')),
    key_insight TEXT,
    source_watermark BIGINT NOT NULL DEFAULT 0 CHECK (source_watermark >= 0),
    generated_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at TIMESTAMPTZ,
    sync_seq BIGINT NOT NULL,
    UNIQUE (user_id, period)
);

CREATE INDEX idx_insight_snapshots_user_sync ON insight_snapshots (user_id, sync_seq);

CREATE TRIGGER trg_insight_snapshots_sync
    BEFORE INSERT OR UPDATE ON insight_snapshots
    FOR EACH ROW EXECUTE FUNCTION touch_sync_metadata();

CREATE TABLE entitlements (
    user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    tier TEXT NOT NULL DEFAULT 'free' CHECK (tier IN ('free', 'pro')),
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'grace_period', 'expired', 'revoked')),
    expires_at TIMESTAMPTZ,
    will_renew BOOLEAN NOT NULL DEFAULT false,
    revenuecat_original_app_user_id TEXT,
    last_event_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_entitlements_updated_at
    BEFORE UPDATE ON entitlements
    FOR EACH ROW EXECUTE FUNCTION touch_updated_at();

CREATE TABLE iap_events (
    event_id TEXT PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    event_type TEXT NOT NULL,
    event_timestamp TIMESTAMPTZ,
    payload JSONB NOT NULL,
    processed_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_iap_events_user_time ON iap_events (user_id, event_timestamp DESC);

CREATE TABLE usage_ledger (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    idempotency_key TEXT NOT NULL,
    operation TEXT NOT NULL CHECK (operation IN ('transcribe', 'reflect', 'insight', 'suggest_skills')),
    model TEXT NOT NULL,
    audio_seconds INTEGER NOT NULL DEFAULT 0 CHECK (audio_seconds >= 0),
    input_tokens INTEGER NOT NULL DEFAULT 0 CHECK (input_tokens >= 0),
    output_tokens INTEGER NOT NULL DEFAULT 0 CHECK (output_tokens >= 0),
    cost_micros BIGINT NOT NULL DEFAULT 0 CHECK (cost_micros >= 0),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (user_id, idempotency_key)
);

CREATE INDEX idx_usage_ledger_user_month ON usage_ledger (user_id, operation, created_at DESC);
CREATE INDEX idx_usage_ledger_daily_cost ON usage_ledger (created_at, cost_micros);
