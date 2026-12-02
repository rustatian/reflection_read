-- +goose Up

-- Allow unauthenticated sign-in and refresh flows running under NOBYPASSRLS app_user
-- to resolve a single matching user_id by exact provider subject or hashed refresh token.
CREATE POLICY auth_identity_lookup ON user_identities
    FOR SELECT
    USING (
        provider = NULLIF(current_setting('app.auth_lookup_provider', true), '')
        AND provider_sub = NULLIF(current_setting('app.auth_lookup_sub', true), '')
    );

CREATE POLICY auth_session_lookup ON user_sessions
    FOR SELECT
    USING (
        refresh_token_hash = decode(NULLIF(current_setting('app.auth_lookup_token_hash', true), ''), 'hex')
    );
