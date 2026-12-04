# SyCore API — usage guide

Wire format **v1** · package version **0.1.0-alpha.1**

This document is the practical reference for using SyCore: the Dart crypto core,
the client SDK, and the six HTTP routes of the blind server. The normative
contract remains [`spec/SPEC.md`](../spec/SPEC.md); where this guide and the spec
disagree, the spec wins.

> **Alpha.** Not audited, not production-ready for high-risk data. Read
> [`SECURITY.md`](../SECURITY.md), [`THREAT_MODEL.md`](../THREAT_MODEL.md),
> [`SECURITY_AUDIT.md`](SECURITY_AUDIT.md) and SPEC §10 before storing anything
> that matters.

---

## Contents

1. [The three layers](#1-the-three-layers)
2. [Install and import](#2-install-and-import)
3. [Identifiers and errors](#3-identifiers-and-errors)
4. [Crypto core API](#4-crypto-core-api)
5. [Client SDK API](#5-client-sdk-api)
6. [HTTP API](#6-http-api)
7. [Recipes](#7-recipes)
8. [Security notes](#8-security-notes)
9. [Verification](#9-verification)

---

## 1. The three layers

```
┌──────────────────────────────────────────────────────────────┐
│ sycore_client — accounts, vaults, HOSN, SAMAM, JAHR, HTTP    │
├──────────────────────────────────────────────────────────────┤
│ sycore_core   — identities, envelopes, AEAD, Argon2, JAHR    │
├──────────────────────────────────────────────────────────────┤
│ server        — FastAPI + SQLite: bytes and names only       │
└──────────────────────────────────────────────────────────────┘
```

| Layer | Package | Knows | Must never know |
|---|---|---|---|
| Core | `sycore_core` | keys, plaintext, AES-GCM, signatures | the network |
| SDK | `sycore_client` | the server URL, local vaults | a second copy of the crypto |
| Server | `server/` | ids, sizes, readership, timestamps | keys, plaintext, the word "HOSN" |

The server has **zero cryptography**. A test fails the build if a cryptographic
term appears in `server/sycore_server/`.

---

## 2. Install and import

The packages are distributed as a git tag, not on pub.dev.

```yaml
# pubspec.yaml of your app
dependencies:
  sycore_client:
    git:
      url: https://github.com/NasreddineLoukriz/SyCore.git
      path: packages/sycore_client
      ref: v0.1.0-alpha.1
  sycore_core:
    git:
      url: https://github.com/NasreddineLoukriz/SyCore.git
      path: packages/sycore_core
      ref: v0.1.0-alpha.1
```

Inside this repository the packages resolve by path (`../sycore_core`), so no
`pub get` against the network is needed.

```dart
// The SDK re-exports the core types an application normally needs.
import 'package:sycore_client/sycore_client.dart';

// The core alone, if you are not talking to an HTTP server.
import 'package:sycore_core/sycore_core.dart' as core;
```

Requires Dart **3.6+**. The core depends on `cryptography` and `pointycastle`;
the SDK adds `http`.

---

## 3. Identifiers and errors

### 3.1 Identifiers

Every id on the wire — user, device, project, domain, resource, recipient,
group — must match:

```
^[A-Za-z0-9_-]{1,64}$
```

Why: the associated data is a `|`-joined string (SPEC §3). An identifier
containing `|` would move a field boundary and make two different resources
produce the same AAD. The core now validates identifiers in the AAD builders
themselves, so this is enforced even if you call `sycore_core` directly.

```dart
core.validId('usr_ali');   // true
core.validId('a|b');       // false
core.checkId('userId', 'a|b'); // throws ArgumentError
```

At the SDK boundary the same rule surfaces as:

```dart
SycoreException('invalid_id', 'userId must match ^[A-Za-z0-9_-]{1,64}$')
```

On the server it is `422 invalid_identifier`.

### 3.2 Error types

| Type | Layer | Shape |
|---|---|---|
| `ArgumentError` | core, programmer misuse | field name + constraint |
| `SycoreCryptoException` | core, refusal to decrypt/verify | `.code` |
| `ServerException` | in-memory test server | `.code` |
| `SycoreApiException` | SDK HTTP transport | `.status`, `.code`, `.isForbidden`, `.isNotFound`, `.isConflict` |
| `SycoreException` | SDK, application-level | `.code`, `.message` |

`SycoreCryptoException` codes:

| Code | Meaning |
|---|---|
| `resource_open_failed` | payload did not authenticate (wrong key, tampering, wrong AAD) |
| `wrap_open_failed` | no wrap for you, or the wrap did not authenticate |
| `vault_unlock_failed` | wrong password, or a malformed vault envelope |

A refusal never distinguishes *which* check failed. That is deliberate: an
attacker learns only "no".

**Fail-closed rule.** No core entry point throws `StateError`,
`FormatException` or a bare `ArgumentError` for attacker-controlled bytes.
Malformed base64, wrong key lengths, bad signatures and missing wraps all become
one of the codes above (or `false` from a `verify*` function).

---

## 4. Crypto core API

### 4.1 Randomness, encoding, hashing

```dart
Uint8List randomBytes(int n);              // CSPRNG
String b64u(List<int> bytes);              // base64url, no padding
Uint8List unb64u(String s);                // decodes, throws on bad input
Uint8List utf8b(String s);

Future<String> shortHash(String value, {int bytes = 8});
Future<Uint8List> seedFromLabel(String label); // demo fixtures only
```

`seedFromLabel` derives a deterministic 32-byte seed from a label with
`SHA-256("sycore/v1/seed|" + label)`. It exists so demos and tests are
reproducible. **Never** use it to turn a password into an identity seed;
production code uses `randomBytes(32)`.

### 4.2 Argon2id

```dart
const params = Argon2Params();               // t=3, m=65536 KiB, p=4
const small  = Argon2Params(t: 2, m: 19456, p: 1);

Uint8List key = argon2id('password', salt, params: params); // 32 bytes
```

Bounds are enforced by `params.validate()` and by `argon2id` itself:

| Field | Allowed |
|---|---|
| `t` | 1 – 64 |
| `m` | 1024 – 1048576 KiB |
| `p` | 1 – 64 |
| extra | `m >= 8 * p` |

The upper bounds matter: a vault envelope is attacker-controlled once it is on
disk or restored from a backup. Unbounded memory/time parameters would turn a
login into a denial of service.

### 4.3 AEAD

```dart
Future<Uint8List> aeadSeal({
  required Uint8List key,     // 32 bytes
  required Uint8List plain,
  required Uint8List aad,
  required Uint8List nonce,   // 12 bytes
});

Future<Uint8List> aeadOpen({
  required Uint8List key,
  required Uint8List sealed,  // ciphertext || 16-byte tag
  required Uint8List aad,
  required Uint8List nonce,
  String code = 'resource_open_failed',
});
```

AES-256-GCM. `aeadOpen` throws `SycoreCryptoException(code)` for every failure,
including a malformed key, nonce or short ciphertext.

### 4.4 Associated data

```dart
Uint8List aad({
  required String kind,        // resource | owner-wrap | recipient-wrap | group-wrap
                               // (any identifier is accepted for custom stores)
  required String projectId,
  required String domain,
  required String resourceId,
  required String ownerId,
  required int version,        // >= 1
  String recipientId = '',     // only for recipient-wrap
});

Uint8List aadVault(String deviceId);
```

Canonical strings:

```
sycore/v1|resource|{project}|{domain}|{resource}|{owner}|{version}|
sycore/v1|owner-wrap|{project}|{domain}|{resource}|{owner}|{version}|
sycore/v1|recipient-wrap|{project}|{domain}|{resource}|{owner}|{version}|{recipient}
sycore/v1|vault|{device}
```

Every identifier is validated. Every field is bound, which is why moving a
ciphertext to another row, domain, owner or version fails to open.

### 4.5 Identity

```dart
// Fresh keys. A seed, if supplied, must be exactly 32 bytes.
Future<Identity> Identity.create(String id, {Uint8List? seed});

// Load keys from a platform keystore / KMS.
Identity.fromKeyPairs(String id, {
  required SimpleKeyPair dh,      // X25519
  required SimpleKeyPair signing, // Ed25519
});

Future<Uint8List> identity.dhPublic();
Future<Uint8List> identity.signingPublic();
Future<String>    identity.fingerprint();   // 9-byte SHA-256, base64url
```

The id is validated in both constructors and `create`.

### 4.6 The trusted directory

```dart
final dir = IdentityDirectory();

await dir.register(identity);                       // from a live Identity
dir.registerPublic('usr_ali', dhPub, signPub);      // from pinned bytes
dir.contains('usr_ali');
dir.dhKeyOf('usr_ali');
dir.signingKeyOf('usr_ali');
```

`registerPublic` requires two 32-byte keys and throws `ArgumentError`
otherwise. The directory is the *only* acceptable source of a public key when
verifying a signature. Never read the key from the payload you are verifying.

### 4.7 Vault

```dart
Future<Vault> Vault.create({
  required String password,
  required String deviceId,
  required Uint8List vk,           // 32-byte vault key
  Uint8List? salt,                 // default 16 random bytes
  Uint8List? nonce,                // default 12 random bytes
  Argon2Params params = const Argon2Params(),
});

Future<Uint8List> vault.unlock(String password);
Future<Vault>     vault.changePassword({
  required String oldPassword,
  required String newPassword,
  Uint8List? salt,
  Uint8List? nonce,
});
Map<String, Object> vault.toJson();
```

The vault is the only place a password is used:

```
password ──Argon2id──▶ KEK ──AES-256-GCM(aadVault(device))──▶ wrapped VK
```

`unlock` reports every failure as `vault_unlock_failed`. The constructor
validates the device id, salt length (1–64), nonce (12) and the wrapped key
(≥ 16 bytes), and rejects out-of-range Argon2 parameters before any work is
done.

### 4.8 Envelopes

```dart
Future<Envelope> seal({
  required String projectId,
  required String domain,
  required String resourceId,
  required String ownerId,
  required Uint8List vaultKey,
  required Identity owner,
  required Uint8List plaintext,
  int version = 1,
  List<Recipient> recipients = const [],
  Uint8List? contentKey,                     // reuse a group key
  Uint8List? nonceContent,
  Uint8List? nonceOwner,
  Map<String, Uint8List> recipientNonces = const {},
});

Future<Recipient> recipientOf(Identity identity);

Future<Uint8List> openAsOwner(Envelope env, Uint8List vaultKey);
Future<Uint8List> openAsRecipient(Envelope env, Identity me);
Future<Uint8List> openContent(Envelope env, Uint8List contentKey);
```

What `seal` writes:

1. a fresh 32-byte content key (unless `contentKey` is given);
2. `ciphertext = AES-GCM(contentKey, plaintext, aad(kind: resource))`;
3. one `owner` wrap: the content key under `vaultKey`;
4. one `recipient` wrap per recipient: the content key under
   `HKDF(X25519(owner, recipient))`.

The "engine" is the wrap count:

| Envelope | Wraps |
|---|---|
| vault | 0 |
| HOSN | 1 owner + 1 recipient |
| SAMAM | 1 owner + N recipients |
| JAHR | 0 wraps, 1 Ed25519 signature |

`Envelope.toJson()` / `Envelope.fromJson()` use the wire keys (`project_id`,
`owner_id`, `wraps`, …).

### 4.9 Groups

```dart
Future<Group> Group.create({
  required String id,
  required String projectId,
  required String domain,
  required List<Recipient> members,
  Uint8List? groupKey,
  int epoch = 1,
});

Future<Envelope> group.sealMessage({
  required String resourceId,
  required String ownerId,
  required Identity owner,
  required Uint8List vaultKey,
  required String plaintext,
});

Group group.rotate({required Iterable<String> remaining});
```

`rotate` keeps only the named members and generates a new epoch key. Removed
members retain the old key, so they keep the history they were entitled to and
lose the future. `Group` validates its ids, its 32-byte key and every member key.

### 4.10 JAHR

```dart
Future<Envelope> publishPublic({
  required String projectId,
  required String domain,
  required String resourceId,
  required String ownerId,
  required Identity owner,
  required List<int> content,
  int version = 1,
});

Future<bool> verifyPublic({
  required Envelope envelope,
  required List<int> content,
  required IdentityDirectory directory,
});

// Deliberately insecure: demonstrates the payload-key attack.
Future<bool> insecureVerifyWithPayloadKey({
  required Envelope envelope,
  required List<int> content,
  required Uint8List attackerPublicKey,
});
```

`verifyPublic` returns `false` — never throws — for a missing signature, an
unknown signer, a malformed signature, a malformed directory key, or content
that does not match. `insecureVerifyWithPayloadKey` is the trap used by the demo
and the Public screen; it exists to *show* why the directory is required.

### 4.11 In-memory blind server (test double)

```dart
final server = BlindServer();
server.put(env, clearance: Clearance.e2ee);
server.fetch('res_1', requester: 'usr_ali');
server.list(projectId: 'prj', domain: 'health', requester: 'usr_ali');
```

It enforces the same metadata rules as the real server: TOFU clearance per
project/domain, id immutability, monotonic versions, no duplicate wrap slots,
and owner-or-named-reader authorisation. It contains no cryptography.

---

## 5. Client SDK API

### 5.1 Constructing a client

```dart
final sycore = SyCore(
  server: Uri.parse('http://127.0.0.1:8787'),
  store: FileVaultStore(namespace: 'default'), // optional
  namespace: 'default',                        // used if store is omitted
);

// Later, always:
sycore.close();
```

| Parameter | Default | Purpose |
|---|---|---|
| `server` | required | base URL of the blind server |
| `store` | `FileVaultStore(namespace: namespace)` | where device envelopes live |
| `namespace` | `'default'` | subdirectory under `~/.sycore` |
| `api` | `Api(server)` | inject an `http.Client` for tests |

### 5.2 Account lifecycle

```dart
Future<Account> register({
  required String userId,
  required String password,
  String deviceId = 'laptop',
});

Future<Account> login({
  required String userId,
  required String password,
  String deviceId = 'laptop',
});

void logout();
Account? get me;
Future<List<String>> devices({String? userId});
Future<void> addDevice({required String deviceId, required String password});
Future<void> changePassword({required String oldPassword, required String newPassword});
```

`register` creates the identity, the vault key and this device's envelope
locally, **then** publishes the two public keys. The local write happens first
on purpose: if the network fails after registration, `login()` can finish the
job instead of leaving a user whose keys the server accepted but whose device
never recorded. That failure is reported as
`SycoreException('registration_incomplete')`.

`login` unlocks the local envelope, rebuilds the identity from its seed, and
compares its public keys with the directory. A disagreement is
`identity_mismatch` — the login refuses rather than silently trusting a server
that swapped keys.

`Account` carries `userId`, `deviceId`, `identity`, `vault`, `vaultKey`, `seed`
and `fingerprint`. Treat `vaultKey` and `seed` as secrets; they exist so the SDK
can add devices and re-wrap the vault without re-encrypting content.

### 5.3 `sycore.vault`

```dart
Map<String, Object> get envelope;   // salt, KDF params, wrapped VK
String get fingerprint;
String get vaultKeyPreview;         // abcd…wxyz, for display
Future<List<String>> devices();
Future<void> addDevice(String deviceId, String password);
Future<void> changePassword(String oldPassword, String newPassword);
```

Adding a device creates a *new* envelope around the *same* vault key. `cli` and
`phone` therefore open the same content with different passwords, and nothing is
re-encrypted.

### 5.4 `sycore.hosn` — one sender, one recipient

```dart
Future<Envelope> send({
  required String to,
  required String project,
  required String domain,
  required String text,
  String? resourceId,
});

Future<List<ResourceMeta>> inbox({
  required String project,
  required String domain,
});

Future<String> open(String resourceId);
Future<Envelope> envelopeOf(String resourceId);
```

`send` resolves `to` through the directory, seals for exactly that person, and
POSTs the envelope. `open` fetches and decrypts as owner or recipient; for a
recipient it first checks that the wrap's `epk` equals the owner's directory DH
key, so a writer cannot claim someone else's id with a fresh key:

| Failure | Code |
|---|---|
| no wrap for this user | `wrap_open_failed` |
| owner id has no directory entry | `sender_unknown` |
| `epk` ≠ directory key | `sender_mismatch` |
| wrap/payload did not authenticate | `wrap_open_failed` / `resource_open_failed` |

### 5.5 `sycore.samam` — groups with an epoch

```dart
Future<GroupInfo> create({
  required String id,
  required String project,
  required String domain,
  required List<String> members,
});

Future<GroupInfo> get(String id);
Future<GroupInfo> addMember(String groupId, String userId);
Future<GroupInfo> removeMember(String groupId, String userId);
Future<Envelope> post({required String groupId, required String text, String? resourceId});
Future<List<ResourceMeta>> timeline(String groupId);
Future<String> open(String resourceId);
```

A group keeps its epoch key **on the device**, sealed under the vault key.
Messages are sealed once with that key and wrapped once per member. Removing a
member rotates the key: they keep the old ciphertexts they already had, and
cannot read anything posted afterwards. `timeline` filters by a local tag
derived from the group id (`msg_<tag>_<random>`), so two groups sharing a
project and domain stay separate without the server learning what a group is.

> **Alpha limitation.** Group state is local to the device that created it. A
> member on another device can decrypt messages addressed to them, but cannot
> post or see the timeline until group state is shared. See
> [`SECURITY_AUDIT.md`](SECURITY_AUDIT.md#4-residual-risks).

### 5.6 `sycore.jahr` — public, signed content

```dart
Future<Envelope> publish({
  required String project,
  required String domain,
  required String text,
  String? resourceId,
});

Future<String> read(String resourceId);            // unverified, anonymous
Future<List<ResourceMeta>> feed({required String project, required String domain});
Future<JahrCheck> verify(String resourceId);       // directory check
Future<String> readVerified(String resourceId);    // text only if verified
Future<Map<String, dynamic>> wire(String resourceId);
```

`read` is the anonymous wire view used by the demo. Application code must use
`readVerified`, which throws `SycoreException('signature_invalid', reason)`
unless the signature verifies against the directory. `JahrCheck.reason` is one
of `ok`, `unknown_signer`, `bad_signature`, `not_public`.

### 5.7 `sycore.operator` — what the database can see

```dart
Future<Map<String, dynamic>> health();
Future<List<Map<String, dynamic>>> audit({int limit = 50});
Future<List<ResourceMeta>> rows({required String project, String? domain, String? as});
Future<String?> policy(String project, String domain);
```

The operator sees metadata and ciphertext, never plaintext. There is no admin
route: `rows` returns exactly the rows the given user is authorised to see.

### 5.8 SDK error codes

| Code | Cause |
|---|---|
| `invalid_id` | an identifier failed the SPEC §1 pattern |
| `device_exists` | this user@device already has a local envelope |
| `no_device_envelope` | no envelope for this user@device on this machine |
| `invalid_vault` | stored envelope is malformed or belongs to another device |
| `wrong_password` | vault unlock failed |
| `registration_incomplete` | local vault saved, identity publish failed — call `login()` |
| `identity_mismatch` | the directory holds different keys for this user |
| `signature_invalid` | `readVerified` refused the post |
| `sender_mismatch` / `sender_unknown` | recipient-side sender check failed |
| `unknown_group` / `not_a_member` | local SAMAM state does not match |
| `locked` | an operation needed an account and none is unlocked |

### 5.9 Custom storage

```dart
abstract interface class VaultStore {
  Future<Map<String, dynamic>?> read(String key);
  Future<void> write(String key, Map<String, dynamic> value);
  Future<void> delete(String key);
  Future<List<String>> keys(String prefix);
}
```

`FileVaultStore` writes JSON files under `~/.sycore/<namespace>/` and is
prototype-grade: no OS keystore, no file-mode hardening. For a real product,
implement `VaultStore` over Keychain / Keystore / a hardware-backed store.
`MemoryVaultStore` is provided for tests.

---

## 6. HTTP API

Base URL: whatever you pass to the SDK, e.g. `http://127.0.0.1:8787`.

### 6.1 Conventions

- JSON in, JSON out. UTF-8.
- Authentication is the header `X-Sycore-User: <user_id>`. There is **no**
  token, no session and no password on the wire. This is a prototype
  simplification, not the wire format.
- Every refusal has one shape and is never cached:
  ```json
  {"error": {"code": "forbidden"}}
  ```
  with `cache-control: no-store`.
- Bodies are capped at **8 MiB**, counted from the stream (a missing or lying
  `Content-Length` does not bypass it) → `413 payload_too_large`.
- `POST /v1/resources` requires the header to equal `envelope.owner_id`.

### 6.2 Routes

#### `POST /v1/identities` → `201`

Publish (or re-assert) a user's two public keys. Trust on first use: the first
keys win; a different key for the same id is `409 key_conflict`.

```json
{"user_id": "usr_ali", "dh_pub": "<base64url>", "sign_pub": "<base64url>"}
```

Response: the stored record with `created_at`.

#### `GET /v1/identities/{user_id}` → `200`

The trusted directory entry.

```json
{"user_id": "usr_ali", "dh_pub": "…", "sign_pub": "…", "created_at": "…"}
```

`404 not_found` if unknown.

#### `POST /v1/resources` → `201`

Store a sealed envelope.

```json
{
  "clearance": "E2EE",
  "envelope": {
    "id": "res_1",
    "project_id": "prj",
    "domain": "health",
    "owner_id": "usr_ali",
    "version": 1,
    "alg": "A256GCM",
    "nonce": "<base64url>",
    "ciphertext": "<base64url>",
    "wraps": [
      {"to": "usr_ali", "kind": "owner", "epk": "…", "nonce": "…", "ct": "…"},
      {"to": "usr_sara", "kind": "recipient", "epk": "…", "nonce": "…", "ct": "…"}
    ],
    "signature": null
  }
}
```

Server-side rules:

| Condition | Result |
|---|---|
| actor ≠ `owner_id` | `403 not_owner` |
| id already used in another project/domain | `409 id_conflict` |
| `version` ≠ previous + 1 | `409 version_conflict` |
| clearance differs from the domain's first clearance | `422 data_poisoning_rejected` |
| `E2EE` without wraps, or without exactly one owner wrap addressed to the owner | `422 invalid_envelope` |
| duplicate `(to, kind)` wrap | `422 invalid_envelope` |
| `JAHR` with wraps, or without a signature | `422 invalid_envelope` |
| identifier fails the pattern | `422 invalid_identifier` |

#### `GET /v1/resources/{resource_id}` → `200`

Fetch one envelope, authorised by metadata: the owner, a user named in `wraps`,
or anyone when the domain's clearance is `JAHR`. Otherwise `403 forbidden`;
unknown id is `404 not_found`.

The response is the envelope exactly as stored, plus `v: 1`.

#### `GET /v1/resources?project_id=…&domain=…` → `200`

Metadata only — never ciphertext:

```json
{
  "project_id": "prj",
  "domain": "health",
  "count": 1,
  "resources": [
    {
      "id": "res_1",
      "project_id": "prj",
      "domain": "health",
      "owner_id": "usr_ali",
      "version": 1,
      "readers": ["usr_ali", "usr_sara"],
      "ciphertext_chars": 96,
      "signed": false,
      "updated_at": "2026-12-03T12:00:00Z"
    }
  ],
  "policy": "E2EE"
}
```

Anonymous listing is allowed but returns only rows in `JAHR` domains.

#### `GET /v1/audit?limit=50` → `200`

Requires `X-Sycore-User` (`401 unauthenticated` otherwise). Returns the audit
tail: `resource.put`, `resource.get`, `read.denied`, `identity.created`,
`identity.rejected`, and so on. `limit` is 1–500.

#### `GET /health` → `200`

Not part of the API surface. Reports `crypto_lines: 0` and table counts.

### 6.3 Status codes

| Status | Codes |
|---|---|
| `400` | `bad_request` |
| `401` | `unauthenticated` |
| `403` | `forbidden`, `not_owner` |
| `404` | `not_found` |
| `409` | `id_conflict`, `version_conflict`, `key_conflict` |
| `413` | `payload_too_large` |
| `422` | `invalid_identifier`, `invalid_envelope`, `invalid_identity`, `invalid_request`, `data_poisoning_rejected` |
| `500` | `identity_unavailable` (should not happen) |

---

## 7. Recipes

### 7.1 Register, log out, log back in

```dart
final sycore = SyCore(server: Uri.parse('http://127.0.0.1:8787'));

final account = await sycore.register(
  userId: 'usr_ali',
  password: 'correct horse battery staple',
  deviceId: 'laptop',
);
print(account.fingerprint);      // compare this out of band

sycore.logout();
final again = await sycore.login(
  userId: 'usr_ali',
  password: 'correct horse battery staple',
);
sycore.close();
```

### 7.2 A second device on the same vault key

```dart
await sycore.vault.addDevice('phone', 'a different passphrase');
sycore.logout();

final phone = SyCore(server: uri, namespace: 'default');
await phone.login(
  userId: 'usr_ali',
  password: 'a different passphrase',
  deviceId: 'phone',
);
print(await phone.vault.devices()); // [laptop, phone]
```

### 7.3 HOSN: send and open

```dart
final env = await ali.hosn.send(
  to: 'usr_sara',
  project: 'prj',
  domain: 'health',
  text: 'Surgery: 15 January, 8:30',
);

for (final row in await sara.hosn.inbox(project: 'prj', domain: 'health')) {
  print('${row.id} readers=${row.readers}');
}
print(await sara.hosn.open(env.id));
```

### 7.4 SAMAM: rotate and verify the boundary

```dart
final g = await ali.samam.create(
  id: 'budget',
  project: 'prj',
  domain: 'finance',
  members: ['usr_sara', 'usr_mona'],
);
final jan = await ali.samam.post(groupId: 'budget', text: 'January budget');

await ali.samam.removeMember('budget', 'usr_mona');
final feb = await ali.samam.post(groupId: 'budget', text: 'February budget');

print(await mona.samam.open(jan.id)); // still allowed
// mona.samam.open(feb.id) → server 403: she is no longer in the wraps
```

### 7.5 JAHR: publish, then verify

```dart
final post = await ali.jahr.publish(
  project: 'prj',
  domain: 'news',
  text: 'The bridge reopens on Monday',
);

// Safe path: text is returned only if the directory signature verifies.
print(await anonymous.jahr.readVerified(post.id));

// Diagnostic path: you learn why it failed.
final check = await anonymous.jahr.verify(post.id);
print('${check.verified} ${check.signer} ${check.reason}');
```

### 7.6 Operator: metadata without content

```dart
for (final row in await ali.operator.rows(project: 'prj')) {
  print('${row.id} ← ${row.ownerId} · ${row.readers} · ${row.ciphertextChars} chars');
}
print(await ali.operator.policy('prj', 'health')); // E2EE
```

### 7.7 Raw HTTP (any language)

```bash
curl -s http://127.0.0.1:8787/v1/identities/usr_ali

curl -s -X POST http://127.0.0.1:8787/v1/resources \
  -H 'content-type: application/json' \
  -H 'X-Sycore-User: usr_ali' \
  -d @envelope.json

curl -s 'http://127.0.0.1:8787/v1/resources?project_id=prj&domain=health' \
  -H 'X-Sycore-User: usr_ali'

curl -s 'http://127.0.0.1:8787/v1/audit?limit=10' \
  -H 'X-Sycore-User: usr_ali'
```

---

## 8. Security notes

These are properties, not suggestions.

1. **The directory decides authorship.** Verify signatures with
   `verifyPublic`/`readVerified`, never with a key carried in the payload.
   `insecureVerifyWithPayloadKey` exists only to demonstrate the attack.
2. **Identifiers are validated everywhere.** Do not build AAD by hand.
3. **Never log `vaultKey`, `seed`, or a password.** `vaultKeyPreview` is the
   only key-shaped value meant for display.
4. **Treat `SycoreApiException.isForbidden` as a normal refusal**, not an
   error: it is what a non-reader is supposed to get.
5. **Fail closed.** A decode/verify failure is a refusal. Do not catch
   `SycoreCryptoException` and fall back to unverified data.
6. **Pin fingerprints out of band.** The directory is trust-on-first-use in
   this alpha; a malicious server can substitute keys before you ever compare.
7. **The server sees metadata** — who wrote, for whom, when, how large, which
   domain — by design. It does not see content.
8. **No forward secrecy, no key revocation.** A stolen identity key can read
   future content sealed to it and forge posts until the directory changes,
   which in v1 it cannot.
9. **`X-Sycore-User` is not authentication.** It is a placeholder for a real
   session token. Do not expose this server to an untrusted network.
10. **`FileVaultStore` is not a keystore.** Use a platform keystore in
    production.

The full findings list, with severity and evidence, is in
[`SECURITY_AUDIT.md`](SECURITY_AUDIT.md).

---

## 9. Verification

```bash
# core: conformance vectors + security regressions
cd packages/sycore_core
dart analyze && dart test

# SDK: accounts, vaults, HOSN, SAMAM, JAHR, error paths
cd ../sycore_client
dart analyze && dart test

# server: authorisation, validation, limits, zero-crypto scan
cd ../../server
./.venv/bin/python -m pytest -q

# offline demonstration (no server, no network)
cd ../../examples
dart run demo.dart

# end-to-end against a live server
cd ../../server && ./run.sh          # terminal 1
cd ../examples && dart run client_demo.dart   # terminal 2
```

Expected on the current `main`: 29 core tests, 12 SDK tests, 17 server tests,
23 offline demo checks, and a clean `dart analyze` / `flutter analyze`.
