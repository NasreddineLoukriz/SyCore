# Changelog

All notable changes to `sycore_client` are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[semantic versioning](https://semver.org/). Pre-1.0 releases are alpha.

## 0.1.0-alpha.3 — 2026-12-04

### Fixed

- A local store built on `aad()` can name its own domain (`kind: 'local_vault'`)
  again. The SDK surfaces the core's shape check instead of a fixed list, so a
  caller is not forced to reuse a wire-format kind for non-wire storage.

## 0.1.0-alpha.2 — 2026-12-04

Security hardening from the source-level audit documented in
[`docs/SECURITY_AUDIT.md`](../docs/SECURITY_AUDIT.md). No wire-format change.

### Security

- Hostile or corrupted vaults are refused instead of crashing: a bad Argon2
  parameter set is `SycoreCryptoException`, not an unbounded KDF run.
- HOSN opens verify the sender's `epk` against the directory
  (`sender_mismatch` / `sender_unknown`), so a writer cannot claim another id.
- JAHR reads use `verifyPublic`; a forged signature returns `false` instead of
  throwing.
- `SyCore.register` writes the local vault before publishing the identity and
  reports `registration_incomplete` when the network fails, so `login()` can
  finish instead of leaving a stranded account.

## 0.1.0-alpha.1 — 2026-12-03

First tagged alpha of the Dart SDK.

### Added

- End-to-end tests for vaults, HOSN, SAMAM and JAHR against an in-memory
  server, including rotation, forgery and authorisation failures.
- `SyCore` accepts an optional `Api` so applications and tests can supply their
  own HTTP client.
- Identifier validation before a request leaves the device (`invalid_id`).

### Fixed

- Vault envelopes created with non-default Argon2 parameters now unlock.
- SAMAM timelines no longer mix two groups that share a project and a domain:
  group messages carry a locally derived `msg_<tag>_<random>` id.
- `operator.audit()` sends the signed-in user, as the server now requires.
- Generated resource ids keep the full base64url alphabet.

### Changed

- `operator.audit()` requires an unlocked account (the server rejects
  anonymous audit reads).

### Known limitations

- The SDK has no forward secrecy or ratchet (SPEC §10).
- `addDevice` writes another envelope on the same machine; moving it to a
  physical device is still an application concern.
- The demo `X-Sycore-User` header is not authentication; a production
  deployment must replace it with a real session token.
