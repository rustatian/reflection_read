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
  { name: "health probe", method: "get", path: "/health", auth: "none", statuses: ["200", "405"] },
  { name: "ready probe", method: "get", path: "/ready", auth: "none", statuses: ["200", "405", "503"] },
  { name: "receive revenuecat webhook", method: "post", path: "/v1/webhooks/revenuecat", auth: "revenuecat", statuses: ["200", "400", "401"] },
  { name: "cloud tasks transcribe worker", method: "post", path: "/internal/tasks/transcribe", auth: "cloudtasks", statuses: ["204", "400", "401", "403", "503"] },
  { name: "cloud tasks reflect worker", method: "post", path: "/internal/tasks/reflect", auth: "cloudtasks", statuses: ["204", "400", "401", "403", "503"] },
  { name: "cloud tasks insight worker", method: "post", path: "/internal/tasks/insight", auth: "cloudtasks", statuses: ["204", "400", "401", "403", "503"] },
];

test("contains only strictly HTTP paths", () => {
  assert.deepEqual(
    Object.keys(spec.paths ?? {}).sort(),
    endpointCases.map((tc) => tc.path).sort(),
  );
});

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
    } else if (tc.auth === "revenuecat") {
      assert.ok(effectiveSecurity.some((entry) => "RevenueCatWebhookAuth" in entry));
    } else if (tc.auth === "cloudtasks") {
      assert.ok(effectiveSecurity.some((entry) => "CloudTasksOidcAuth" in entry));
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
    "forbidden",
    "method_not_allowed",
    "service_unavailable",
  ]) {
    assert.ok(codes.includes(required), `Missing ErrorCode ${required}`);
  }
});
