# Changelog

All notable changes to `sycore_core` are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[semantic versioning](https://semver.org/). Pre-1.0 releases are alpha.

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
