-- +goose Up

-- Prerequisite: app_user must exist with LOGIN and NOBYPASSRLS before migrations run.

ALTER TABLE users ENABLE ROW LEVEL SECURITY;
ALTER TABLE users FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON users
    FOR ALL
    USING (id = app_current_user_id())
    WITH CHECK (id = app_current_user_id());

-- +goose StatementBegin
DO $$
DECLARE
    tbl TEXT;
    tenant_tables TEXT[] := ARRAY[
        'user_identities',
        'user_sessions',
        'user_books',
        'user_skills',
        'user_book_skills',
        'user_focus_skills',
        'notes',
        'reflections',
        'reflection_actions',
        'insight_snapshots',
        'entitlements',
        'iap_events',
        'usage_ledger'
    ];
BEGIN
    FOREACH tbl IN ARRAY tenant_tables LOOP
        EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', tbl);
        EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', tbl);
        EXECUTE format(
            'CREATE POLICY tenant_isolation ON %I FOR ALL USING (user_id = app_current_user_id()) WITH CHECK (user_id = app_current_user_id())',
            tbl
        );
    END LOOP;
END
$$;
-- +goose StatementEnd

GRANT USAGE ON SCHEMA public TO app_user;
GRANT USAGE, SELECT ON SEQUENCE sync_seq TO app_user;
GRANT EXECUTE ON FUNCTION
    app_current_user_id(),
    touch_updated_at(),
    touch_sync_metadata(),
    touch_book_sync_from_skills()
TO app_user;

GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE
    books_catalog,
    book_search_cache,
    users,
    user_identities,
    user_sessions,
    user_books,
    user_skills,
    user_book_skills,
    user_focus_skills,
    notes,
    reflections,
    reflection_actions,
    insight_snapshots,
    entitlements,
    iap_events,
    usage_ledger
TO app_user;
