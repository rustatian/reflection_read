-- +goose NO TRANSACTION
-- +goose Up

ALTER TABLE usage_ledger
    VALIDATE CONSTRAINT usage_ledger_operation_check;
