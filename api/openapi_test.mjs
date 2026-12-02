import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const apiDir = path.dirname(fileURLToPath(import.meta.url));
const specPath = path.join(apiDir, "openapi.yaml");

function loadBundledSpec() {
  const out = execFileSync(
    "npx",
    ["--yes", "@redocly/cli@2", "bundle", specPath, "--ext", "json"],
    { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
  );
  return JSON.parse(out);
}

function resolveRef(doc, maybeRef) {
  if (!maybeRef || typeof maybeRef !== "object" || !maybeRef.$ref) {
    return maybeRef;
  }
  const parts = maybeRef.$ref.replace(/^#\//, "").split("/");
  let cur = doc;
  for (const part of parts) {
    cur = cur?.[part];
  }
  assert.ok(cur, `Unresolved $ref: ${maybeRef.$ref}`);
  return cur;
}

const spec = loadBundledSpec();

test("uses OpenAPI 3.1 and declares production server", () => {
  assert.match(spec.openapi, /^3\.1\.\d+$/);
  assert.ok(Array.isArray(spec.servers) && spec.servers.length >= 1);
  assert.equal(
    spec.servers[0].url,
    "https://reflection-read-api-isx25dxi2a-ez.a.run.app",
  );
});

const endpointCases = [
  { name: "health probe", method: "get", path: "/health", auth: "none", statuses: ["200"] },
  { name: "ready probe", method: "get", path: "/ready", auth: "none", statuses: ["200", "503"] },
  { name: "apple auth", method: "post", path: "/v1/auth/apple", auth: "none", statuses: ["200", "400", "401"] },
  { name: "google auth", method: "post", path: "/v1/auth/google", auth: "none", statuses: ["200", "400", "401"] },
  { name: "refresh session", method: "post", path: "/v1/auth/refresh", auth: "none", statuses: ["200", "401"] },
  { name: "logout session", method: "post", path: "/v1/auth/logout", auth: "bearer", statuses: ["204", "401"] },
  { name: "get me", method: "get", path: "/v1/me", auth: "bearer", statuses: ["200", "401"] },
  { name: "patch me", method: "patch", path: "/v1/me", auth: "bearer", idempotency: true, statuses: ["200", "400", "401", "409"] },
  { name: "init avatar upload", method: "post", path: "/v1/me/avatar-init", auth: "bearer", idempotency: true, statuses: ["200", "400", "401", "409"] },
  { name: "record ai consent", method: "post", path: "/v1/me/consent", auth: "bearer", statuses: ["200", "400", "401"] },
  { name: "delete account", method: "delete", path: "/v1/me", auth: "bearer", statuses: ["204", "401"] },
  { name: "search catalog books", method: "get", path: "/v1/books/search", auth: "bearer", statuses: ["200", "400", "401", "429"] },
  { name: "suggest book skills", method: "post", path: "/v1/books/suggest-skills", auth: "bearer", statuses: ["200", "400", "401", "403", "429", "503"] },
  { name: "list library books", method: "get", path: "/v1/library/books", auth: "bearer", statuses: ["200", "401"] },
  { name: "add library book", method: "post", path: "/v1/library/books", auth: "bearer", idempotency: true, statuses: ["201", "400", "401", "409"] },
  { name: "get library book", method: "get", path: "/v1/library/books/{id}", auth: "bearer", statuses: ["200", "401", "404"] },
  { name: "update library book", method: "patch", path: "/v1/library/books/{id}", auth: "bearer", idempotency: true, statuses: ["200", "400", "401", "404"] },
  { name: "delete library book", method: "delete", path: "/v1/library/books/{id}", auth: "bearer", statuses: ["204", "401", "404"] },
  { name: "init custom cover upload", method: "post", path: "/v1/library/books/{id}/cover-init", auth: "bearer", idempotency: true, statuses: ["200", "400", "401", "404"] },
  { name: "list book notes", method: "get", path: "/v1/library/books/{id}/notes", auth: "bearer", statuses: ["200", "401", "404"] },
  { name: "create text note", method: "post", path: "/v1/library/books/{id}/notes", auth: "bearer", idempotency: true, statuses: ["201", "400", "401", "404"] },
  { name: "init voice note upload", method: "post", path: "/v1/library/books/{id}/notes/voice-init", auth: "bearer", idempotency: true, statuses: ["201", "400", "401", "404", "413"] },
  { name: "update note", method: "patch", path: "/v1/notes/{id}", auth: "bearer", idempotency: true, statuses: ["200", "400", "401", "404"] },
  { name: "delete note", method: "delete", path: "/v1/notes/{id}", auth: "bearer", statuses: ["204", "401", "404"] },
  { name: "enqueue voice transcription", method: "post", path: "/v1/notes/{id}/transcribe", auth: "bearer", idempotency: true, statuses: ["202", "400", "401", "403", "404", "413", "429", "503"] },
  { name: "get voice audio playback url", method: "get", path: "/v1/notes/{id}/audio-url", auth: "bearer", statuses: ["200", "401", "404"] },
  { name: "generate book reflection", method: "post", path: "/v1/library/books/{id}/reflections/generate", auth: "bearer", idempotency: true, statuses: ["200", "202", "401", "403", "404", "429", "503"] },
  { name: "get latest book reflection", method: "get", path: "/v1/library/books/{id}/reflections/latest", auth: "bearer", statuses: ["200", "401", "404"] },
  { name: "create book action", method: "post", path: "/v1/library/books/{id}/actions", auth: "bearer", idempotency: true, statuses: ["201", "400", "401", "404"] },
  { name: "update reflection action", method: "patch", path: "/v1/actions/{id}", auth: "bearer", idempotency: true, statuses: ["200", "400", "401", "404"] },
  { name: "delete reflection action", method: "delete", path: "/v1/actions/{id}", auth: "bearer", statuses: ["204", "401", "404"] },
  { name: "get reading insights", method: "get", path: "/v1/insights", auth: "bearer", statuses: ["200", "400", "401"] },
  { name: "refresh reading insights", method: "post", path: "/v1/insights/refresh", auth: "bearer", idempotency: true, statuses: ["200", "202", "401", "403", "429", "503"] },
  { name: "sync billing entitlements", method: "post", path: "/v1/billing/sync", auth: "bearer", statuses: ["200", "401", "503"] },
  { name: "receive revenuecat webhook", method: "post", path: "/v1/webhooks/revenuecat", auth: "revenuecat", statuses: ["200", "400", "401"] },
  { name: "pull sync deltas", method: "get", path: "/v1/sync", auth: "bearer", statuses: ["200", "400", "401"] },
];

for (const tc of endpointCases) {
  test(`endpoint contract: ${tc.name}`, () => {
    const pathItem = spec.paths?.[tc.path];
    assert.ok(pathItem, `Missing path ${tc.path}`);
    const op = pathItem[tc.method];
    assert.ok(op, `Missing ${tc.method.toUpperCase()} ${tc.path}`);
    assert.ok(op.operationId, `Missing operationId for ${tc.method.toUpperCase()} ${tc.path}`);

    const effectiveSecurity = op.security ?? spec.security ?? [];
    if (tc.auth === "none") {
      assert.deepEqual(effectiveSecurity, []);
    } else if (tc.auth === "bearer") {
      assert.ok(effectiveSecurity.some((entry) => "BearerAuth" in entry));
    } else if (tc.auth === "revenuecat") {
      assert.ok(effectiveSecurity.some((entry) => "RevenueCatWebhookAuth" in entry));
    }

    const params = [...(pathItem.parameters ?? []), ...(op.parameters ?? [])].map((p) =>
      resolveRef(spec, p),
    );
    if (tc.idempotency) {
      const idem = params.find((p) => p.in === "header" && p.name === "Idempotency-Key");
      assert.ok(idem, `Missing Idempotency-Key header on ${tc.method.toUpperCase()} ${tc.path}`);
      assert.ok(
        op.responses?.["409"],
        `Missing 409 Conflict response on idempotent ${tc.method.toUpperCase()} ${tc.path}`,
      );
    }

    for (const status of tc.statuses) {
      assert.ok(
        op.responses?.[status],
        `Missing status ${status} on ${tc.method.toUpperCase()} ${tc.path}`,
      );
    }
  });
}

const uuidCases = [
  { name: "valid RFC 9562 UUIDv7 with variant 8", value: "01957d4a-3b2c-7e10-8a4f-1234567890ab", valid: true },
  { name: "valid RFC 9562 UUIDv7 with variant b", value: "01957d4a-3b2c-7fff-b000-abcdef012345", valid: true },
  { name: "rejects UUIDv4", value: "550e8400-e29b-41d4-a716-446655440000", valid: false },
  { name: "rejects invalid variant nibble c", value: "01957d4a-3b2c-7e10-ca4f-1234567890ab", valid: false },
  { name: "rejects uppercase hex", value: "01957D4A-3B2C-7E10-8A4F-1234567890AB", valid: false },
  { name: "rejects non-uuid string", value: "not-a-uuid", valid: false },
];

for (const tc of uuidCases) {
  test(`UUIDv7 pattern: ${tc.name}`, () => {
    const pattern = spec.components?.schemas?.UUIDv7?.pattern;
    assert.ok(pattern, "Missing components.schemas.UUIDv7.pattern");
    assert.equal(new RegExp(pattern).test(tc.value), tc.valid);
  });
}

test("error envelope defines required structured error codes", () => {
  const codes = spec.components?.schemas?.ErrorCode?.enum ?? [];
  for (const required of [
    "validation_error",
    "unauthorized",
    "consent_required",
    "not_found",
    "conflict",
    "payload_too_large",
    "quota_exceeded",
    "rate_limited",
    "service_unavailable",
  ]) {
    assert.ok(codes.includes(required), `Missing ErrorCode ${required}`);
  }
});

test("sync endpoint defines cursor pagination and entity tombstones", () => {
  const syncOp = spec.paths?.["/v1/sync"]?.get;
  const params = (syncOp?.parameters ?? []).map((p) => resolveRef(spec, p));
  const cursor = params.find((p) => p.in === "query" && p.name === "cursor");
  const limit = params.find((p) => p.in === "query" && p.name === "limit");
  assert.ok(cursor && resolveRef(spec, cursor.schema)?.minimum === 0 && cursor.schema?.default === 0);
  assert.ok(limit && limit.schema?.default === 200 && limit.schema?.maximum === 500);

  const syncResp = spec.components?.schemas?.SyncResponse;
  for (const field of ["next_cursor", "has_more", "server_time", "books", "skills", "notes", "reflections", "actions", "insight_snapshots", "profile", "entitlement"]) {
    assert.ok(syncResp?.properties?.[field], `SyncResponse missing field ${field}`);
  }

  for (const entity of ["UserBook", "UserSkill", "Note", "Reflection", "ReflectionAction", "InsightSnapshot"]) {
    const schema = spec.components?.schemas?.[entity];
    for (const field of ["id", "updated_at", "deleted_at", "sync_seq"]) {
      assert.ok(schema?.properties?.[field], `${entity} missing sync field ${field}`);
    }
  }
});

const screenSchemaCases = [
  {
    name: "My Library book card fields",
    schema: "UserBook",
    fields: ["id", "catalog_book_id", "title", "author", "published_year", "page_count", "current_page", "progress_percent", "status", "cover_url", "skills", "notes_count", "started_at", "finished_at"],
  },
  {
    name: "My Library tab counters",
    schema: "LibraryCounts",
    fields: ["reading", "read", "want_to_read", "all"],
  },
  {
    name: "Add a Book catalog search item",
    schema: "BookSearchItem",
    fields: ["catalog_book_id", "isbn13", "title", "author", "published_year", "page_count", "cover_url", "suggested_skills"],
  },
  {
    name: "Book Detail voice and text note fields",
    schema: "Note",
    fields: ["id", "user_book_id", "kind", "content", "waveform_peaks", "audio_duration_sec", "audio_size_bytes", "transcription_status", "created_at"],
  },
  {
    name: "Book Detail voice init signed PUT response",
    schema: "VoiceInitResponse",
    fields: ["note", "upload_url", "upload_headers", "expires_at", "max_bytes"],
  },
  {
    name: "Book Detail structured reflection fields",
    schema: "Reflection",
    fields: ["id", "user_book_id", "version", "status", "what_stayed", "where_stuck", "aha_moments", "personal_connections", "summary_short", "source_notes_watermark", "generated_at", "stale"],
  },
  {
    name: "Book Detail reflection action checklist fields",
    schema: "ReflectionAction",
    fields: ["id", "user_book_id", "reflection_id", "text", "is_completed", "completed_at", "is_user_edited", "sort_order"],
  },
  {
    name: "Insights totals, themes, timeline, and key insight",
    schema: "InsightsResponse",
    fields: ["period", "totals", "themes", "timeline", "snapshot"],
  },
  {
    name: "Me reader profile, consent, entitlement, and quota",
    schema: "MeResponse",
    fields: ["id", "display_name", "role_headline", "bio", "avatar_url", "focus_skills", "ai_consent_at", "entitlement", "quota"],
  },
];

for (const tc of screenSchemaCases) {
  test(`prototype screen mapping: ${tc.name}`, () => {
    const schema = spec.components?.schemas?.[tc.schema];
    assert.ok(schema, `Missing schema ${tc.schema}`);
    for (const field of tc.fields) {
      assert.ok(schema.properties?.[field], `Schema ${tc.schema} missing field ${field}`);
    }
  });
}
