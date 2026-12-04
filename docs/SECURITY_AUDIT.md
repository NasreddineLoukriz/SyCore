# Security audit — `sycore_core`, `sycore_client`, blind server

**Date:** 2026-12-03
**Scope:** wire format v1 implementation at tag `v0.1.0-alpha.1`
**Commit under review:** `db427d8` plus the fixes described here
**Status:** fixes applied on `main`; protocol-level issues deferred to v2 are
listed under [Residual risks](#4-residual-risks)

> This is an internal, source-level audit, not a third-party penetration test.
> It covers the code in this repository and the documented protocol. It does
> **not** cover the Flutter UI's rendering, the host operating system, the
> cryptographic libraries' assembly, or side channels.

---

## Contents

1. [Method](#1-method)
2. [Summary](#2-summary)
3. [Findings and fixes](#3-findings-and-fixes)
4. [Residual risks](#4-residual-risks)
5. [Verified properties](#5-verified-properties)
6. [Reproducing the checks](#6-reproducing-the-checks)
7. [What was not tested](#7-what-was-not-tested)

---

## 1. Method

| Activity | Detail |
|---|---|
| Static review | every file in `packages/sycore_core/lib/src`, `packages/sycore_client/lib/src`, `server/sycore_server`, plus tests, SPEC §1–§10, `THREAT_MODEL.md`, `SECURITY.md` |
| Dynamic probing | a throwaway Dart probe called each public primitive with malformed ids, missing/tampered wraps, malformed keys/signatures, hostile Argon2 parameters, and re-signed JAHR rows |
| Differential checks | the same inputs through the SDK and the server, to confirm where validation actually happens |
| Regression tests | `packages/sycore_core/test/security_test.dart`, additions to `packages/sycore_client/test/client_test.dart` and `server/tests/test_api.py` |
| Dependency review | `dart pub outdated` for both packages; Python requirements read by hand |

Threat model used: the server is honest-but-curious and may be malicious; the
network is untrusted; other users are untrusted; the local device is trusted
while unlocked but the files it leaves behind may be copied.

---

## 2. Summary

| ID | Finding | Severity | Status |
|---|---|---|---|
| F-1 | AAD builders accepted identifiers containing `\|` | High | Fixed |
| F-2 | Missing/mislabelled wrap threw `StateError` | Medium | Fixed |
| F-3 | Tampered wrap reported `resource_open_failed` | Low | Fixed |
| F-4 | Argon2 parameters were unbounded | High | Fixed |
| F-5 | Malformed keys/signatures/base64 crashed verification | Medium | Fixed |
| F-6 | `registerPublic` accepted wrong-length keys | Medium | Fixed |
| F-7 | Identity published before the local vault was saved | Medium | Fixed |
| F-8 | Concurrent first registration could 500 | Medium | Fixed |
| F-9 | Duplicate/wrong-owner wraps were not rejected | Medium | Fixed |
| F-10 | Body limit could be bypassed with chunked encoding | Medium | Fixed |
| F-11 | `verifyWithPayloadKey` looked like a safe API | Low | Fixed |
| F-12 | `Group` accepted invalid ids/keys | Low | Fixed |
| F-13 | JAHR signature does not bind `version` | High | **Residual (v2)** |
| F-14 | TOFU directory: server can substitute keys | High | **Residual** |
| F-15 | Recipient did not verify the sender's claimed id | Medium | Fixed (partial) |
| F-16 | `FileVaultStore` is not a keystore | High | **Residual** |
| F-17 | Unauthenticated header, `CORS *`, open audit/health | High | **Residual (prototype)** |
| F-18 | No forward secrecy, no revocation, replay possible | High | **Residual (design)** |
| F-19 | SAMAM group state is device-local | Medium | **Residual** |
| F-20 | 64-bit group timeline tag | Low | Accepted |

"Fixed" means code and a regression test are in this repository. "Residual"
means the risk is real, understood, and cannot be removed without breaking wire
v1 or replacing the prototype's deployment model.

---

## 3. Findings and fixes

### F-1 — AAD ambiguity from unvalidated identifiers (High, fixed)

**Where:** `packages/sycore_core/lib/src/crypto.dart` — `aad`, `aadVault`.

**Evidence.** Before the fix, the AAD was built by interpolating fields without
validation:

```dart
aad(kind: 'resource', projectId: 'p|q', domain: 'd',
    resourceId: 'r', ownerId: 'o', version: 1)
// → bytes of "sycore/v1|resource|p|q|d|r|o|1|"
```

That string is indistinguishable from a resource in project `p`, domain `q`,
resource `d`, owner `r`, version `1`, owner id `o`.

**Impact.** Associated data is the only thing that binds a ciphertext to its
row. If two different coordinate tuples can produce the same AAD, a caller
using `sycore_core` directly can create colliding envelopes. The SDK and the
HTTP server already rejected `|` in ids, so this was not remotely exploitable
through the shipped client — but `sycore_core` is public API, and the check
belonged at the primitive, not only at the two callers.

**Fix.** `checkId` validates every identifier in `aad`, `aadVault`,
`jahrCanonicalWithDigest`, `seal`, `publishPublic`, `Identity.create`,
`Identity.fromKeyPairs`, `IdentityDirectory.registerPublic`, `Group`, and
`Vault`. `aad` also rejects a malformed `kind` (anything outside the SPEC §1
identifier alphabet, so it cannot contain `|`) and `version < 1`. A `kind`
outside the four wire-format values is accepted when it is a well-formed
identifier, so an application can use the core for its own storage.

**Tests.** `test/security_test.dart` → "identifiers and AAD".

---

### F-2 — Missing or mislabelled wrap threw `StateError` (Medium, fixed)

**Where:** `packages/sycore_core/lib/src/envelope.dart` — `contentKeyAsOwner`,
`contentKeyAsRecipient`.

**Evidence.** The code used `firstWhere` with no `orElse`:

```dart
final w = env.wraps.firstWhere((w) => w.to == me.id);
// Bad state: No element
```

It also matched only `to`, not `kind`, so a recipient could pick up the owner
wrap if the ids collided.

**Impact.** Any envelope that did not contain a wrap for the caller crashed the
caller with an internal `StateError` instead of a protocol refusal. In a UI this
is a denial of service; in a service it is an unhandled exception. It also
leaked the implementation type across the API boundary.

**Fix.** A single `_wrapFor(env, to, kind)` scans for both fields and throws
`SycoreCryptoException('wrap_open_failed')`. No `StateError` remains in any
open path.

**Tests.** "a missing wrap is wrap_open_failed, not StateError".

---

### F-3 — Tampered wrap reported the payload error code (Low, fixed)

**Where:** `envelope.dart`, `crypto.dart`.

**Evidence.** A tampered recipient wrap produced
`SycoreCryptoException(resource_open_failed)`. SPEC §9 assigns wrap failures
`wrap_open_failed`.

**Impact.** Callers that branch on the code (retry, re-fetch, re-wrap) took the
wrong path, and the error no longer matched the documented contract.

**Fix.** `aeadOpen` takes a `code` parameter (default `resource_open_failed`);
all wrap paths pass `wrap_open_failed`.

**Tests.** "a tampered recipient wrap is wrap_open_failed".

---

### F-4 — Unbounded Argon2 parameters (High, fixed)

**Where:** `crypto.dart` — `Argon2Params`, `argon2id`; `vault.dart` — `Vault`.

**Evidence.** `Argon2Params(m: 1)` and `Argon2Params(m: 1 << 30)` were both
accepted and passed to the KDF. A vault record is a file on disk or a restored
backup, i.e. attacker-controlled input.

**Impact.** Two directions:

- **Weak parameters** (small `m`/`t`) silently reduce the cost of an offline
  guessing attack against a stolen vault.
- **Huge parameters** make `unlock()` allocate gigabytes or spin for minutes,
  a denial of service triggered by opening a crafted vault.

**Fix.** Explicit bounds, checked in the constructor, in `validate()`, and again
in `argon2id` before any allocation:

| Field | Range |
|---|---|
| `t` | 1 – 64 |
| `m` | 1024 – 1048576 KiB |
| `p` | 1 – 64 |
| relation | `m >= 8 * p` |

`Vault` additionally validates the device id, salt (1–64 bytes), nonce (12) and
wrapped key (≥ 16 bytes), and `unlock()` maps every failure to
`vault_unlock_failed`.

**Tests.** "out-of-range parameters are refused", "a vault refuses a
non-12-byte nonce", plus an SDK test that a hostile vault record is
`invalid_vault` rather than an OOM.

---

### F-5 — Malformed keys/signatures crashed verification (Medium, fixed)

**Where:** `jahr.dart` — `verifyPublic`; `envelope.dart` — base64 decoding.

**Evidence.**

- A directory entry with a short signing key produced `ArgumentError` from
  `Ed25519().verify`.
- A signature of `"!!!!"` produced `FormatException` from base64 decoding.
- Malformed `ct`, `nonce` or `epk` in a wrap escaped as decoding exceptions.

**Impact.** A malicious row or directory entry could crash a verifier instead
of being refused. That defeats the fail-closed property: callers cannot treat
"exception" as "not verified" if the process dies.

**Fix.**

- `verifyPublic` and `insecureVerifyWithPayloadKey` wrap the whole check in
  `try/catch` and return `false`.
- Signature length is checked (64 bytes) and directory key length (32 bytes).
- A private `_b64(value, code)` maps malformed base64 to the caller's protocol
  code, and `_aad(code, build)` maps invalid identifiers the same way.
- `registerPublic` rejects non-32-byte keys at the boundary.

**Tests.** "a malformed signature returns false, not an exception", "a
malformed directory key is refused at registration", client test "JAHR
readVerified refuses a forged signature".

---

### F-6 — `registerPublic` accepted wrong-length keys (Medium, fixed)

**Where:** `identity.dart`.

**Impact.** A 31- or 33-byte key was stored and only failed later, deep inside
`Ed25519.verify` or `X25519.sharedSecretKey`, with a library exception. Bound
checks at the edge are cheaper and safer than exceptions in the middle.

**Fix.** Both keys must be exactly 32 bytes; otherwise `ArgumentError`.

---

### F-7 — Identity published before the local vault was saved (Medium, fixed)

**Where:** `packages/sycore_client/lib/src/sycore.dart` — `register`.

**Evidence.** The original order was:

```dart
await _publishIdentity(identity);   // server now has the keys
_account = Account(...);
await _saveDevice(_account!);       // ...but the device may fail here
```

**Impact.** If the process died or the disk write failed after the server
committed, the user had an identity on the server and no local vault. `login()`
had nothing to unlock, and a retry hit `identity_mismatch` because new keys no
longer matched the directory.

**Fix.** Persist the device envelope first, then publish. If publishing fails,
the SDK raises `SycoreException('registration_incomplete')` and the local vault
is still usable: `login()` completes the registration by publishing the same
keys.

**Tests.** Client test "a failed identity publish leaves a recoverable local
vault" injects a 503 on `POST /v1/identities`, then logs in successfully.

---

### F-8 — Concurrent first registration could return 500 (Medium, fixed)

**Where:** `server/sycore_server/store.py` — `put_identity`.

**Evidence.** Two requests for a new user both ran `SELECT` (null), then both
`INSERT`; SQLite's unique constraint raised `IntegrityError`, which surfaced as
a 500.

**Impact.** A race between two devices registering the same id turned a
well-defined conflict into a server error and a stack trace in the log.

**Fix.** `INSERT ... ON CONFLICT(user_id) DO NOTHING`, then re-read under
`BEGIN IMMEDIATE` (file-backed databases). The winner inserts; the loser reads
the winner's row and gets `409 key_conflict` if the keys differ, or the same row
if they match. The audit log records the rejection.

**Tests.** `test_concurrent_identity_registration_never_500s` runs six threads
and asserts every outcome is `ok` or `key_conflict`, never an exception.

---

### F-9 — Duplicate and wrong-owner wraps were not rejected (Medium, fixed)

**Where:** `store.py` — `put_resource`.

**Evidence.** Two identical `(to, kind)` wraps hit the `wraps` primary key
during insert, producing a 500. An `E2EE` envelope whose only `owner` wrap was
addressed to a different user was accepted: the owner could no longer open it,
but the server counted the other user as a reader.

**Impact.** One was an availability bug, the other let a writer craft a row
whose stated `owner_id` did not own the key — confusing authorisation and
reader counts.

**Fix.** Before insert:

- reject any repeated `(to, kind)` with `422 invalid_envelope`;
- for `E2EE`, require exactly one `owner` wrap and require its `to` to equal
  `owner_id`.

The in-memory `BlindServer` applies the same rules so tests and demos match.

**Tests.** "malformed wrap sets are rejected"; the two existing envelope-shape
tests still pass.

---

### F-10 — Body limit bypass via chunked encoding (Medium, fixed)

**Where:** `server/sycore_server/main.py`.

**Evidence.** The middleware only inspected `Content-Length`. A chunked request,
or one with no length header, reached the router unbounded.

**Impact.** Memory exhaustion from a single client; the 8 MiB limit was
advisory rather than enforced.

**Fix.** The middleware reads the request stream with a running total and
returns `413 payload_too_large` the moment it exceeds `MAX_BODY_BYTES`, then
hands the cached bytes to the router. A malformed or lying `Content-Length` is
also rejected.

**Tests.** "body limit counts bytes" checks a declared oversize body and a
two-chunk streamed body.

---

### F-11 — `verifyWithPayloadKey` looked like a legitimate API (Low, fixed)

**Where:** `jahr.dart`, plus the demo and the Public screen.

**Impact.** A function named `verifyWithPayloadKey` invites production use, and
using it defeats the entire authorship model: an attacker signs their own
content with their own key and passes.

**Fix.** Renamed to `insecureVerifyWithPayloadKey`, with a doc comment stating
that it exists only to demonstrate the attack. The old name remains as a
`@Deprecated` alias so existing code compiles. The demo, client demo and UI now
call the explicit name.

**Tests.** "the payload-key helper is insecure, verifyPublic is not".

---

### F-12 — `Group` accepted invalid ids and keys (Low, fixed)

**Where:** `group.dart`.

**Fix.** The constructor validates the group id, project, domain, the 32-byte
group key, every member id and every member public key. `rotate` still throws
`StateError` for a non-member because that is a caller bug, and the SDK checks
membership before calling it.

---

### F-15 — Recipient did not verify the sender's claimed id (Medium, fixed)

**Where:** `sycore_client/lib/src/sycore.dart` — `HosnFeature.open`.

**Evidence.** Before the fix, any writer could POST an envelope with
`owner_id: "usr_ali"` while wrapping the content key with a key they generated.
A recipient saw "from Ali", decrypted successfully, and had no signal that the
wrap was not Ali's.

**Impact.** Identity spoofing between peers. The server accepted the row because
writes only require the actor header to match `owner_id`, and that header is
itself unauthenticated in this prototype.

**Fix.** For recipient opens, `_verifySender` fetches the owner's directory
entry and requires `wrap.epk == directory.dh_pub` before attempting the
decryption. Failures are `sender_unknown` (no directory entry) or
`sender_mismatch` (different key).

**Limit.** This binds the sender to the *directory's* claim, not to a
cryptographically authenticated identity. A malicious server that controls the
directory can still lie; see F-14.

**Tests.** "a writer cannot claim a sender id with a different key".

---

## 4. Residual risks

These are not fixed here. Each says why, and what a real deployment should do.

### F-13 — JAHR signatures do not bind `version` (High)

**Evidence.** `publishPublic` signs
`sycore/v1|jahr|{project}|{domain}|{resource}|{owner}|{digest}`. `version` is
outside the canonical string. Re-serialising a valid row with `version: 99` and
verifying it returns `true`.

**Impact.** A malicious server can present the same authenticated content under
a different version number. It cannot change the content, project, domain, id
or owner. The practical effect is on optimistic concurrency and rollback
detection: a client cannot use `version` as evidence of freshness from the
signature alone.

**Why not fixed now.** The canonical string is part of wire v1 and of the
published conformance vectors. Adding `version` invalidates every existing
signature and every vector, which is a breaking format change and needs a
versioned canonical form, new vectors, and a migration story.

**Interim guidance.** Treat `version` as server-asserted metadata. Do not use
it as a security decision. v2 should sign a versioned canonical structure that
includes `version`, `alg` and the wrap count.

### F-14 — Trust-on-first-use identity directory (High)

The directory is whatever the server says it is. A malicious server can return
its own keys for a user before that user's real keys are pinned, and then read
or forge everything for that identity.

**Partial mitigations in place:**

- `login` compares the keys derived from the local seed with the directory and
  refuses with `identity_mismatch` on disagreement.
- Recipient opens compare the wrap's `epk` with the directory key (F-15), so a
  peer cannot claim another user's id even if the server cooperates only
  passively.
- Fingerprints are displayed so humans can compare them out of band.

**Recommendation.** Pin fingerprints on first contact; sign directory entries
and make key changes append-only; treat a key change as a security event.

### F-16 — `FileVaultStore` is not a platform keystore (High)

It writes JSON under `~/.sycore/<namespace>/` with no OS keystore, no explicit
file mode, and no hardware binding. The vault key is encrypted under an
Argon2id-derived KEK, so a copied file is not plaintext, but an attacker with
the file can mount an offline password-guessing attack limited only by the
Argon2 parameters.

**Recommendation.** Implement `VaultStore` over Keychain/Keystore/TPM, set
`0600`, rate-limit unlock attempts, and consider a device-bound secret in
addition to the password.

### F-17 — Prototype authentication and exposure (High)

- `X-Sycore-User` is a plain header with no token, signature or session. Anyone
  who can reach the server can act as any user id.
- CORS is `allow_origins=["*"]`.
- `/v1/audit` is readable by any authenticated user, across users.
- `/health` is public and reports row counts.

**Why not fixed now.** Replacing the header changes the deployment model and is
explicitly out of scope for the v1 wire format; the server README and SPEC §10
already call it a stand-in. The remaining items are prototype conveniences.

**Recommendation.** Real session tokens, restrictive CORS, per-user audit
scoping (or an operator role), and a health endpoint that reports only liveness.

### F-18 — No forward secrecy, no revocation, replay (High, design)

Static X25519 and Ed25519 keys mean a compromised identity key decrypts
everything ever sealed to it and can forge future posts. The server can replay
old rows or withhold new ones, and clients have no signed log to detect it.
There is no revocation or rotation procedure in v1.

These are stated in `THREAT_MODEL.md` and SPEC §10. Fixing them requires a
different protocol (ratchets, signed transparency log, key rotation), not a
patch.

### F-19 — SAMAM group state is device-local (Medium)

The epoch key is sealed under the creating device's vault key and stored
locally. A member on another device can decrypt messages addressed to them, but
cannot post to the group or reconstruct the timeline, because they do not have
the group key or the local tag. Membership changes are not signed, so a member
cannot prove the member list is current.

**Recommendation.** Share signed group state (id, epoch, members, key wrapped
per member) as an envelope, and authenticate membership transitions.

### F-20 — 64-bit group timeline tag (Low, accepted)

`shortHash(..., bytes: 8)` truncates SHA-256 to 64 bits for the
`msg_<tag>_<random>` namespace. This is a grouping convenience, not a security
boundary: collisions only mix two timelines in a UI filter, and the ciphertext
still fails to open for the wrong group. 64 bits is adequate for that purpose.

---

## 5. Verified properties

The audit also confirmed properties that were already correct, and added tests
where they were not covered:

- **The server contains no cryptography.** `test_api.py` scans
  `server/sycore_server/` and fails on cryptographic terms; `/health` reports
  `crypto_lines: 0`.
- **Listing never returns content.** Only ids, owners, readers, sizes,
  timestamps and policy.
- **AAD binds the row.** Moving a ciphertext to another project, domain, id,
  owner or version fails to open (`conformance_test.dart` §5).
- **Read authorisation is metadata-only.** Owner, named reader, or a `JAHR`
  domain; everything else is `403`, including anonymous reads of `E2EE` rows.
- **Id reuse across tenancy is refused** (`409 id_conflict`), and the first
  write fixes `(project, domain, owner)`.
- **Writes are serialised** with `BEGIN IMMEDIATE`, so two writers cannot both
  claim the same next version.
- **Clearance is TOFU per project/domain**; switching to `PLAIN` after `E2EE`
  is `422 data_poisoning_rejected`.
- **The password never leaves the device.** The vault record contains only a
  salt, a nonce, Argon2 parameters and the wrapped VK.
- **Vault key rotation does not touch content.** `changePassword` re-wraps the
  same VK.
- **The public-key directory cannot be silently swapped** on login: the SDK
  compares the local seed's keys and refuses with `identity_mismatch`.

---

## 6. Reproducing the checks

```bash
# core: conformance + security regressions
cd packages/sycore_core
dart analyze
dart test                      # 29 tests

# SDK: account lifecycle, HOSN, SAMAM, JAHR, sender check, hostile vault
cd ../sycore_client
dart analyze
dart test                      # 12 tests

# server: authorisation, races, wrap shape, body limit, zero-crypto scan
cd ../../server
./.venv/bin/python -m pytest -q   # 17 tests

# examples still build and run offline
cd ../../examples
dart analyze
dart run demo.dart             # 23 checks, exit 0

# Flutter app
cd ../apps/sycore_app
flutter analyze
flutter test
```

The specific regression for each finding lives in:

| Finding | Test |
|---|---|
| F-1 | `security_test.dart` → identifiers and AAD |
| F-2, F-3 | `security_test.dart` → envelope opening fails closed |
| F-4 | `security_test.dart` → Argon2 and vault bounds; `client_test.dart` → hostile vault |
| F-5 | `security_test.dart` → JAHR verification |
| F-6 | `security_test.dart` → malformed directory key |
| F-7 | `client_test.dart` → failed publish leaves a recoverable vault |
| F-8, F-9, F-10 | `test_api.py` → identity race, malformed wraps, body limit |
| F-11 | `security_test.dart` → payload-key helper |
| F-15 | `client_test.dart` → writer cannot claim a sender id |

---

## 7. What was not tested

- **Side channels.** No timing, cache or power analysis of Argon2id, AES-GCM,
  X25519 or Ed25519.
- **The cryptographic libraries.** `cryptography` and `pointycastle` are used
  as shipped; their correctness and constant-time behaviour are out of scope.
- **Supply chain.** `osv-scanner` and `pip-audit` are not installed in this
  environment, so no vulnerability database was queried. `dart pub outdated`
  shows only a major-version lag on the `lints` dev dependency.
- **The Flutter UI.** Only the crypto/SDK call sites were reviewed.
- **Deployment.** TLS termination, reverse proxies, container hardening, disk
  encryption and backup handling are not covered.
- **Fuzzing.** Inputs were hand-crafted, not generated by a fuzzer.

A production deployment needs an external audit that covers these, especially
the cryptographic core and the directory/identity model.
