-- +goose Up

-- Allow the migration role owning app_daily_ai_cost_micros to sum usage_ledger across
-- tenants under FORCE ROW LEVEL SECURITY while preserving app_user tenant isolation.
-- +goose StatementBegin
DO $$
BEGIN
    EXECUTE format(
        'CREATE POLICY usage_ledger_cost_rollup_read ON usage_ledger FOR SELECT TO %I USING (true)',
        current_user
    );
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION app_daily_ai_cost_micros(
    p_day_start TIMESTAMPTZ,
    p_day_end TIMESTAMPTZ
) RETURNS BIGINT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
    SELECT COALESCE(SUM(cost_micros), 0)::BIGINT
    FROM public.usage_ledger
    WHERE created_at >= p_day_start AND created_at < p_day_end;
$$;
-- +goose StatementEnd

REVOKE ALL ON FUNCTION app_daily_ai_cost_micros(TIMESTAMPTZ, TIMESTAMPTZ) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app_daily_ai_cost_micros(TIMESTAMPTZ, TIMESTAMPTZ) TO app_user;
