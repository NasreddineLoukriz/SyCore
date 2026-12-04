# Changelog

All notable changes to `sycore_core` are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[semantic versioning](https://semver.org/). Pre-1.0 releases are alpha.

## 0.1.0-alpha.3 — 2026-12-04

### Fixed

- `aad()` validates `kind` for shape instead of membership. A custom kind such
  as `local_vault` is accepted when it is a well-formed identifier; a kind that
  could shift the `|`-joined fields (for example `not|a-kind`) is still rejected.
  The AAD bytes produced for the four wire kinds are unchanged.

## 0.1.0-alpha.2 — 2026-12-04

Security hardening from the source-level audit documented in
[`docs/SECURITY_AUDIT.md`](../docs/SECURITY_AUDIT.md). No wire-format change;
the v1 conformance vectors are unchanged.

### Security

- AAD identifiers are validated at every public entry point, closing an
  ambiguity class for callers that use the core without the SDK or server.
- Envelope opening fails closed with `SycoreCryptoException` instead of leaking
  `StateError`, `FormatException` or `ArgumentError`.
- Argon2id parameters are bounded (`t` 1–64, `m` 1024–1048576 KiB, `p` 1–64,
  `m >= 8 * p`), so a crafted vault cannot weaken the KDF or exhaust memory.
- `verifyPublic` returns `false` for malformed input instead of throwing.
- `IdentityDirectory.registerPublic` requires two 32-byte keys.
- `verifyWithPayloadKey` is renamed `insecureVerifyWithPayloadKey`, with a
  deprecated alias.

## 0.1.0-alpha.1 — 2026-12-03

First tagged alpha of the wire-format v1 client core.

### Added

- Identifier helpers (`validId`) and `shortHash`, used by the SDK to keep
  client-side resource ids namespaced without teaching the server about groups.
- Argon2 parameters are preserved end to end: a vault envelope created with
  non-default `t/m/p` unlocks with those same parameters.

### Security

- The public surface is still the protocol primitives from `spec/SPEC.md` v1:
  AES-256-GCM, X25519, Ed25519, HKDF-SHA256 and Argon2id.
- No wire bytes changed in this release. Existing v1 envelopes remain readable.

### Known limitations

- No forward secrecy and no post-compromise security (SPEC §10).
- Metadata (owner, domain, readership, size, time) is visible by design.
- The identity directory is TOFU; there is no key transparency yet.
