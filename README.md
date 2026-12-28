# Reflection Read

Reflection Read is a native iPhone application and Go modular monolith on Google Cloud Platform for recording private text and voice thoughts while reading books, generating optional AI reflections, tracking actions, and viewing reading insights over time. All stored user content uses client-side zero-knowledge end-to-end encryption (E2EE) so the server stores only opaque ciphertext and encrypted binary blobs.

## Architecture

![Reflection Read system architecture](docs/diagrams/architecture.svg)

## Open a saved library

The first launch after this update needs an online account check. On later launches, the app compares the account in Keychain with the owner of the SwiftData library. You can read saved books and notes while the app verifies the session.

All three tabs stay visible. If the check fails because the service is unavailable, you can still read saved content in **Library**. The app retries when the connection returns. You can also select **Try again** in any tab. Editing, **Insights** and **Me** require a successful account check.

## Sync a library

In **Me**, turn on **Sync library** with Pro. The app encrypts your content on this iPhone. It uses iCloud Keychain to unlock the library on your other approved Apple devices. To use a recovery code instead, select **Set up without iCloud Keychain**.

On the iPhone where you set up or replaced the recovery code, open **Recovery options** before you sign out to save a copy. The app asks you to authenticate on your iPhone before it shows the stored code. A new device can take time to receive the key. If the library stays locked, select **Try again** or **Use recovery code**. If you lose the recovery code and access to all copies of the key, Reflection Read cannot restore the encrypted library.

Turn off **Sync library** to pause transfers on this iPhone. The app keeps saved content and pending changes. Signing out removes local data, including changes that have not synced.

## Optional On-Device Speech, Stateless Cloud AI, and Cost Guards

The app asks for permission when you select a Cloud AI feature or turn on **Cloud AI** in **Me**. After you allow Cloud AI, the app can send new or edited notes and voice transcripts for automatic summaries. You can turn off **Cloud AI** in **Me**. This choice does not change library sync.

Voice notes are captured locally on iPhone as 32 kbps AAC `.m4a` files (`<= 2 MiB`) and encrypted with streaming AES-256-GCM (`RRE1`) before direct upload to private Google Cloud Storage via 5-minute V4 signed PUT URLs on Pro. When enabled on supported OS locales, Apple's built-in `SpeechAnalyzer` (`0 MB` app bundle) transcribes voice notes locally without network access. For languages not supported on device (such as Polish) or when a reader asks a question about a book's notes or generates a note summary, reflection, reflection question, action suggestion, insight, or skill suggestion with Cloud AI enabled, the client sends only that single request over TLS to stateless `AiService` RPCs (`TranscribeAudio`, `GenerateReflection`, `GenerateInsight`, `SuggestBookSkills`, `SummarizeNote`, `AskBookNotes`, `GenerateReflectQuestion`, `SuggestActionOptions`) in Cloud Run (`europe-west4`), which call Vertex AI `gemini-helium` (`GOOGLE_CLOUD_LOCATION=global`) ephemerally in RAM with zero DB/GCS content storage, zero payload logging, explicit `ThinkingLevel` controls (`MINIMAL` for skill tags, `LOW` for transcription, note summaries, insights, reflection questions, and action options, `MEDIUM` for reflections and note Q&A), `ThoughtsTokenCount` accounting, monthly tier quotas (`5 min / 2 reflections / 2 insights / 60 note summaries / 15 note chat questions / 15 reflect questions / 10 action suggestions` Free vs `120 min / 30 reflections / 30 insights / 600 note summaries / 200 note chat questions / 200 reflect questions / 100 action suggestions` Pro), and a daily global cost circuit breaker.

![On-device speech, stateless Cloud AI, and server cost guards](docs/diagrams/ai-pipeline-cost-guards.svg)

## Multi-Tenant RLS Isolation and Zero-Knowledge E2EE Sync

All tenant metadata and opaque ciphertext live in Cloud SQL PostgreSQL 18 behind `FORCE ROW LEVEL SECURITY` enforced against the `NOBYPASSRLS` `app_user` role. Free accounts store up to 5 books locally on device with zero cloud content storage, while Pro (`$2.99/mo` or `$24.99/yr`) unlocks unlimited books, E2EE vault creation and sync writes (`CreateVault`, `RotateRecoveryKey`, `PushRecords`, `InitBlobUpload`), and 5 GiB encrypted media backup while read and cleanup RPCs stay accessible after downgrade. Each Pro reader's 256-bit master key (`K_user`) is generated on device with Apple `CryptoKit`, stored in Apple Keychain (with iCloud Keychain for automatic setup or device-only storage for manual setup), and wrapped with a 256-bit Crockford Base32 Recovery Key using `HKDF-SHA256` and `AES-256-GCM` in `user_vaults`. All books, notes, transcripts, quotes, Ask My Notes chat threads and messages, reflections, actions, insights, and profile fields sync through `SyncService.PushRecords` and `SyncService.PullRecords` as opaque client-encrypted JSON envelopes in `encrypted_records` with optimistic version checks (`expected_version`) bound into AES-GCM AAD, while encrypted voice recordings, custom covers, and avatars store as `users/{uid}/blobs/{blob_id}.enc` in GCS via `InitBlobUpload`, `GetBlobDownloadURL`, and `DeleteBlob` under a 5 GiB per-user quota. Mutating sync pushes run inside per-tenant advisory-locked transactions (`WithTenantWriteTx`) so `sync_seq` values commit strictly in order for `REPEATABLE READ` cursor delta pulls, and `MeService.DeleteMe` revokes sessions and Apple refresh tokens, deletes the RevenueCat customer and all GCS objects under `users/{uid}/`, and hard-deletes the user row cascading all tenant tables.

![Multi-tenant Row-Level Security isolation and zero-knowledge E2EE sync](docs/diagrams/multi-tenancy-sync.svg)

## Repository Layout

- [backend/](backend/) - Go 1.27 modular monolith (`cmd/api`, `cmd/migrate`, public `/health`, `/ready`, `/privacy`, and `/support` routes, and `internal/{auth,me,billing,vault,ai,books,deltas,media,db,server}`).
- [ios/](ios/) - Native SwiftUI iPhone application (`ReflectionRead.xcodeproj` with OIDC sign-in, `My Library`, `Add a Book` live search/ISBN scanning/encrypted custom cover uploads, `Book Notes` with 32 kbps AAC voice capture, optional `0 MB` on-device Apple `SpeechAnalyzer` transcription, stateless ephemeral cloud transcription, collapsible `AI summary` cards with expandable original note or transcript, `Ask My Notes` per-book chat lists with editable titles, persisted history, grounded answers, and clickable `Related notes` links, and encrypted audio playback, `Book Quotes` for manually saved passages with optional page or location and personal notes, `Book Reflection` structured cards and action checklists, 100% local `Reading Insights` and `My Reading Timeline`, `Me` reader profile with encrypted library sync, optional recovery codes, encrypted avatar sync, 100% local offline GDPR data export, Cloud AI and offline speech privacy toggles, and account deletion, and StoreKit 2 + RevenueCat Pro subscriptions, paywall, and Offer Code redemption) and local Swift package (`Packages/ReflectionReadCore` with generated `grpc-swift-2` stubs, Keychain auth, `CryptoKit` E2EE vault, record codec, and `RRE1` streaming blob encryption, stateless `AiAPIClientProtocol`, `LocalDataExportBuilder`, UUIDv7 IDs, SwiftData store, ordered Outbox queue, `SyncService` ciphertext push/pull with conflict LWW merge, and direct GCS `URLSession` media transfers).
- [proto/](proto/) - Protobuf contracts for ConnectRPC and `grpc-swift-2` (`AuthService`, `MeService`, `BillingService`, `VaultService`, `AiService`, `BookService`, `SyncService`).
- [api/](api/) - OpenAPI 3.1 contract for health probes and `POST /v1/webhooks/revenuecat`.
- [infra/](infra/) - Terraform configuration for GCP (Cloud SQL, Direct VPC Egress, GCS buckets, Secret Manager, Workload Identity Federation, Artifact Registry, Cloud Billing budget) and local PostgreSQL role init scripts.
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
node --test api/openapi_test.mjs
```

Run iOS lint and unit tests on macOS (Xcode 27.2 / iOS 27.2 Simulator):

```sh
swift format lint --strict --recursive --parallel --configuration ios/.swift-format ios/ReflectionRead ios/ReflectionReadTests ios/Packages/ReflectionReadCore/Package.swift ios/Packages/ReflectionReadCore/Sources/ReflectionReadCore ios/Packages/ReflectionReadCore/Tests
swift test --package-path ios/Packages/ReflectionReadCore
xcodebuild test -project ios/ReflectionRead.xcodeproj -scheme ReflectionRead -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```
