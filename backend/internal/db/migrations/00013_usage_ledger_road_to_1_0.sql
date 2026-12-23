-- +goose Up
SET LOCAL lock_timeout = '3s';

ALTER TABLE usage_ledger
    DROP CONSTRAINT IF EXISTS usage_ledger_operation_check;

ALTER TABLE usage_ledger
    ADD CONSTRAINT usage_ledger_operation_check
    CHECK (operation IN (
        'transcribe',
        'reflect',
        'insight',
        'suggest_skills',
        'summarize_note',
        'ask_notes',
        'reflect_question',
        'suggest_actions'
    )) NOT VALID;
