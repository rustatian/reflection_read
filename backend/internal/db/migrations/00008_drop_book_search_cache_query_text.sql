-- +goose Up

ALTER TABLE book_search_cache DROP COLUMN IF EXISTS query_text;
