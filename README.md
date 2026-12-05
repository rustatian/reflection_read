# Reflection Read

Reflection Read is a native iPhone application and Go modular monolith on Google Cloud Platform for recording text and voice thoughts while reading books, generating structured AI reflections, tracking actions, and viewing reading insights over time.

## Architecture

![Reflection Read system architecture](docs/diagrams/architecture.svg)

## Voice Pipeline, AI Reflections, and Cost Guards

Voice notes upload directly from iOS to private Google Cloud Storage via 5-minute V4 signed PUT URLs for asynchronous storage, while optional on-device Apple `SpeechAnalyzer` (`0 MB` bundle) and stateless ephemeral EU `AiService` RPCs (`TranscribeAudio`, `GenerateReflection`, `GenerateInsight`, `SuggestBookSkills`) transcribe <= 2 MiB audio or generate strict JSON Schema reflections and insights in Cloud Run RAM via EU Vertex AI `gemini-4-hydrogen` / `gemini-3.5-flash-lite` (`GOOGLE_CLOUD_LOCATION=eu`) with zero DB/GCS content persistence and zero payload logging. Legacy asynchronous Cloud Tasks (`europe-west1`) workers at `/internal/tasks/{transcribe,reflect,insight}` use zero-copy `gs://` URIs behind five server-side cost and quality gates.

![Zero-copy voice pipeline, structured reflections, insights, and server cost guards](docs/diagrams/ai-pipeline-cost-guards.svg)

## Multi-Tenant RLS Isolation and Delta Sync

All tenant data lives in Cloud SQL PostgreSQL 18 behind `FORCE ROW LEVEL SECURITY` enforced against the `NOBYPASSRLS` `app_user` role. Client-side E2EE vault metadata (`user_vaults`) stores opaque client-wrapped master keys (`HKDF-SHA256` + `AES-256-GCM` via Apple `CryptoKit`) locked by each reader's 256-bit Recovery Key, with optional iCloud Keychain sync. Sensitive legacy user text columns (`users`, `user_identities.email`, `notes.content`, `reflections`, `reflection_actions.text`, `insight_snapshots.key_insight`, and `idempotency_keys.response_payload`) use per-user AES-256-GCM envelope encryption whose data encryption keys (`user_keys`) are wrapped by a regional Cloud KMS key in `europe-west4`; deleting an account removes `user_keys` and `user_vaults` to crypto-shred live rows and backups. Mutating RPCs and AI workers run inside per-tenant advisory-locked transactions (`WithTenantWriteTx`) so `sync_seq` values commit strictly in order for `REPEATABLE READ` cursor delta pulls (`SyncService.PullDelta`).

![Multi-tenant Row-Level Security isolation and offline-first delta sync](docs/diagrams/multi-tenancy-sync.svg)

## Repository Layout

- [backend/](backend/) - Go 1.27 modular monolith (`cmd/api`, `cmd/migrate`, public `/health`, `/ready`, `/privacy`, and `/support` routes, and `internal/{auth,me,billing,vault,ai,books,library,insights,deltas,tasks,media,envelope,db,server}`).
- [ios/](ios/) - Native SwiftUI iPhone application (`ReflectionRead.xcodeproj` with OIDC sign-in, `My Library`, `Add a Book` live search/ISBN scanning/custom cover uploads, `Book Notes` with 32 kbps AAC voice capture, optional `0 MB` on-device Apple `SpeechAnalyzer` transcription, stateless ephemeral EU transcription, and inline playback, `Book Reflection` structured cards and action checklists, `Reading Insights`, `My Reading Timeline`, `Me` reader profile with client-side E2EE Encryption Vault setup/unlock/key-rotation, 100% local offline GDPR data export, Cloud AI and offline speech privacy toggles, and account deletion, and StoreKit 2 + RevenueCat Pro subscriptions, paywall, and Offer Code redemption) and local Swift package (`Packages/ReflectionReadCore` with generated `grpc-swift-2` stubs, Keychain auth, `CryptoKit` E2EE vault and `RRE1` streaming blob encryption, stateless `AiAPIClientProtocol`, `LocalDataExportBuilder`, UUIDv7 IDs, SwiftData `VersionedSchema`, ordered Outbox queue, `SyncService.PullDelta` LWW merge, and direct GCS `URLSession` media transfers).
- [proto/](proto/) - Protobuf contracts for ConnectRPC and `grpc-swift-2` (`AuthService`, `MeService`, `BillingService`, `VaultService`, `AiService`, `BookService`, `LibraryService`, `InsightService`, `SyncService`).
- [api/](api/) - OpenAPI 3.1 contract for health probes, `POST /v1/webhooks/revenuecat`, and OIDC-authenticated `/internal/tasks/*` worker endpoints.
- [infra/](infra/) - Terraform configuration for GCP (Cloud SQL, Cloud KMS, Direct VPC Egress, GCS buckets, Cloud Tasks, Secret Manager, Workload Identity Federation) and local PostgreSQL role init scripts.
- [docs/diagrams/](docs/diagrams/) - SVG architecture diagrams kept aligned with every pull request.

## Local Development

Start PostgreSQL 18 with the `migrator` and `app_user` roles:

```sh
docker compose up -d
```

Run database migrations and backend tests:

```sh
cd backend
go test -race -count=1 ./...
golangci-lint run ./...
```

Validate Protobuf and OpenAPI contracts from the repository root:

```sh
buf lint
buf build --as-file-descriptor-set -o /dev/null
buf generate --template buf.gen.swift.yaml
```

Run iOS unit tests on macOS (Xcode 27.2 / iOS 27.2 Simulator):

```sh
swift test --package-path ios/Packages/ReflectionReadCore
xcodebuild test -project ios/ReflectionRead.xcodeproj -scheme ReflectionRead -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```
