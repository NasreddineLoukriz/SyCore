# Changelog

SyCore releases are cut from `main` as git tags and GitHub releases. The
wire-format specification, the Dart packages, the blind server and the demo app
share one version.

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
