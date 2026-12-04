# Changelog

SyCore releases are cut from `main` as git tags and GitHub releases. The
wire-format specification, the Dart packages, the blind server and the demo app
share one version.

## v0.1.0-alpha.3 — 2026-12-04 — custom AAD kinds

`aad()` validated `kind` against a fixed list. That rejected a legitimate
caller: SyStep's local AES-256-GCM vault tags its records with
`kind: 'local_vault'`, which the core had accepted before the audit hardening.
The rule is now shape, not membership — `kind` must be a SPEC §1 identifier, so
it still cannot contain `|` and cannot shift the fields that follow it.

No wire-format change: the four wire kinds (`resource`, `owner-wrap`,
`recipient-wrap`, `group-wrap`) produce exactly the same AAD bytes, and the v1
conformance vectors are unchanged.

### Fixed

- `aad(kind: …)` accepts any well-formed identifier, including
  application-defined kinds such as `local_vault`, and still rejects a malformed
  one (`not|a-kind`) with `ArgumentError`.

### Versions

- `sycore_core`, `sycore_client` and `sycore_app` are `0.1.0-alpha.3`.

## v0.1.0-alpha.2 — 2026-12-04 — security audit hardening

A source-level audit of `sycore_core`, `sycore_client` and the blind server.
Findings, evidence and residual risks are in
[`docs/SECURITY_AUDIT.md`](docs/SECURITY_AUDIT.md); the full usage guide is
[`docs/API.md`](docs/API.md).

### Security and correctness

- **AAD identifiers are validated in the core.** `aad`, `aadVault`,
  `jahrCanonicalWithDigest` and every public entry point now reject ids outside
  `^[A-Za-z0-9_-]{1,64}$`, closing an AAD-ambiguity class for callers that use
  `sycore_core` directly without the SDK or server.
- **Envelope opening fails closed.** A missing or mislabelled wrap is
  `SycoreCryptoException('wrap_open_failed')` instead of `StateError`; a
  tampered wrap reports the SPEC §9 code, not the payload code. Malformed
  base64, nonces and keys never escape as `FormatException`/`ArgumentError`.
- **Argon2id parameters are bounded.** `t` 1–64, `m` 1024–1048576 KiB,
  `p` 1–64, `m >= 8 * p`, enforced in `Argon2Params`, `argon2id` and the
  `Vault` constructor. A crafted vault can no longer weaken the KDF or trigger
  an out-of-memory unlock.
- **Verification returns `false`, never crashes.** `verifyPublic` and the
  payload-key helper refuse malformed signatures, short directory keys and bad
  base64. `IdentityDirectory.registerPublic` requires two 32-byte keys.
- **Registration is recoverable.** `SyCore.register` writes the local vault
  before publishing the identity and reports `registration_incomplete` if the
  network fails, so `login()` can finish instead of leaving a stranded account.
- **Recipients verify the sender.** HOSN opens compare the wrap's `epk` with
  the owner's directory DH key (`sender_mismatch`/`sender_unknown`), so a writer
  cannot claim another id with a freshly generated key.
- **The payload-key helper is named for what it is.**
  `verifyWithPayloadKey` is now `insecureVerifyWithPayloadKey`, with a
  deprecated alias.
- **Server: concurrent registration never 500s.** Identity creation uses
  `INSERT ... ON CONFLICT DO NOTHING` plus a re-read under `BEGIN IMMEDIATE`;
  the loser gets `key_conflict`.
- **Server: malformed wrap sets are refused.** Duplicate `(to, kind)` wraps and
  an `E2EE` envelope without exactly one owner wrap addressed to the owner are
  `422 invalid_envelope`.
- **Server: the body limit counts bytes.** The middleware caps the streamed
  body at 8 MiB, so a missing or lying `Content-Length` cannot bypass it.
- **The in-memory server mirrors the real one** on id immutability, duplicate
  wrap slots, versions and TOFU clearance.

### Documentation

- `docs/API.md`: core, SDK and HTTP API reference, error tables and recipes.
- `docs/SECURITY_AUDIT.md`: findings, severity, evidence, remediation and the
  risks that remain (notably JAHR signatures not binding `version`, and the
  TOFU directory).
- `README.md` and `server/README.md` now link both documents and reflect the
  current test counts.

### Verification

- `sycore_core`: `dart analyze` clean, **29 tests** (conformance + security).
- `sycore_client`: `dart analyze` clean, **12 tests**.
- `server`: **17 tests**, including the zero-crypto scan.
- `apps/sycore_app`: `flutter analyze` clean, 5 tests.
- `examples`: `dart analyze` clean; `demo.dart` exits 0 with 23 checks;
  `client_demo.dart` completes against a live server.

### Versions

- `sycore_core`, `sycore_client` and `sycore_app` are `0.1.0-alpha.2`.
- Wire format unchanged: v1, same conformance vectors.

## v0.1.0-alpha.1 — 2026-12-03

First alpha intended for evaluation and integration feedback. **Not audited,
not production-ready for high-risk data.**

### Security and correctness

- **Identifiers are validated.** The server and SDK reject anything outside
  `^[A-Za-z0-9_-]{1,64}$`. This closes an AAD-ambiguity class where a `|` in an
  id could shift the associated-data fields.
- **Resource ids are immutable across tenancy.** Reusing an id in a different
  project/domain is rejected with `409 id_conflict` instead of silently moving
  a row. The first write fixes `(project_id, domain, owner_id)`.
- **Writes are serialised.** The server takes `BEGIN IMMEDIATE` around the
  read-then-write of `version`, so concurrent updates cannot both succeed.
- **Audit requires a user.** `/v1/audit` now returns `401` without
  `X-Sycore-User`.
- **Request limits.** Envelope fields are length-bounded and an over-sized body
  is rejected with `413`.
- **SAMAM timelines are isolated.** Group messages carry a locally derived
  `msg_<tag>_<random>` id; two groups in the same project/domain no longer
  appear in each other's timeline.
- **Vault KDF parameters are honoured.** A device envelope with non-default
  Argon2id `t/m/p` unlocks correctly.
- **`sycore_client` has tests** for vault, HOSN, SAMAM and JAHR, including
  rotation, forgery and authorisation failures.

### Changed

- The wire contract now records the implemented version rule
  (`version = current + 1`) and states identifier validation and id
  immutability normatively in `spec/SPEC.md`.
- `sycore_core`, `sycore_client` and `sycore_app` are `0.1.0-alpha.1`.

### Known limitations

- No forward secrecy, no post-compromise security, no key transparency.
- Metadata is visible by design (SPEC §10).
- `X-Sycore-User` is a demo stand-in for authentication, not a session token.
- `addDevice` creates another envelope on the same machine; moving it to a
  separate device is left to the application.

### Verification

- `sycore_core`: `dart analyze` clean, 14 tests.
- `sycore_client`: `dart analyze` clean, 8 tests.
- `server`: 14 tests, including the zero-cryptography scan.
- `apps/sycore_app`: `flutter analyze` clean (Flutter 3.50's
  `material_ui`/`cupertino_ui` packages), 5 tests.
- End-to-end walkthrough against a live server: `examples/client_demo.dart`.
