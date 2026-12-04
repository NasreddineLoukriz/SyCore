/// SYCORE v1 — primitives, encoding and associated-data construction.
///
/// Everything here is pure client-side. No key ever leaves the device.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:pointycastle/export.dart' as pc;

/// Argon2id parameters. Defaults match SPEC.md §2.
///
/// The bounds are deliberately generous but finite. A vault envelope is
/// attacker-controlled input once it is on disk or imported from a backup, and
/// unbounded `m`/`t` would otherwise let a crafted envelope turn a login into
/// an out-of-memory or CPU denial of service.
class Argon2Params {
  const Argon2Params({this.t = 3, this.m = 65536, this.p = 4});

  static const int minIterations = 1;
  static const int maxIterations = 64;
  static const int minMemoryKib = 1024;
  static const int maxMemoryKib = 1048576; // 1 GiB
  static const int minParallelism = 1;
  static const int maxParallelism = 64;

  /// Iterations.
  final int t;

  /// Memory in KiB.
  final int m;

  /// Parallelism.
  final int p;

  /// Reject parameters that are outside the supported, safe range.
  void validate() {
    if (t < minIterations || t > maxIterations) {
      throw ArgumentError.value(
          t, 't', 'must be between $minIterations and $maxIterations');
    }
    if (m < minMemoryKib || m > maxMemoryKib) {
      throw ArgumentError.value(
          m, 'm', 'must be between $minMemoryKib and $maxMemoryKib KiB');
    }
    if (p < minParallelism || p > maxParallelism) {
      throw ArgumentError.value(
          p, 'p', 'must be between $minParallelism and $maxParallelism');
    }
    if (m < 8 * p) {
      throw ArgumentError.value(m, 'm', 'must be at least 8 * p');
    }
  }

  Map<String, Object> toJson() =>
      {'alg': 'argon2id', 'v': 19, 't': t, 'm': m, 'p': p};
}

final Random _rng = Random.secure();

/// Cryptographically secure random bytes.
Uint8List randomBytes(int n) {
  final out = Uint8List(n);
  for (var i = 0; i < n; i++) {
    out[i] = _rng.nextInt(256);
  }
  return out;
}

/// Argon2id (RFC 9106). Returns a 32-byte key derived from a password.
Uint8List argon2id(String password, Uint8List salt,
    {Argon2Params params = const Argon2Params()}) {
  params.validate();
  if (salt.isEmpty) {
    throw ArgumentError.value(salt, 'salt', 'must not be empty');
  }
  final p = pc.Argon2Parameters(
    pc.Argon2Parameters.ARGON2_id,
    salt,
    desiredKeyLength: 32,
    iterations: params.t,
    memory: params.m,
    lanes: params.p,
    version: pc.Argon2Parameters.ARGON2_VERSION_13,
  );
  final gen = pc.Argon2BytesGenerator()..init(p);
  final out = Uint8List(32);
  gen.deriveKey(Uint8List.fromList(utf8.encode(password)), 0, out, 0);
  return out;
}

/// HKDF-SHA256.
Future<Uint8List> hkdf({
  required Uint8List ikm,
  required Uint8List salt,
  required String info,
  int length = 32,
}) async {
  final kdf = Hkdf(hmac: Hmac.sha256(), outputLength: length);
  final key = await kdf.deriveKey(
    secretKey: SecretKey(ikm),
    nonce: salt,
    info: utf8.encode(info),
  );
  return Uint8List.fromList(await key.extractBytes());
}

final AesGcm _aes = AesGcm.with256bits();

/// AES-256-GCM seal. Output is `ciphertext || tag(16)`.
///
/// [aad] is mandatory: a ciphertext with no associated data is a protocol
/// error (SPEC.md §3).
Future<Uint8List> aeadSeal({
  required Uint8List key,
  required Uint8List plain,
  required Uint8List aad,
  required Uint8List nonce,
}) async {
  if (key.length != 32) {
    throw ArgumentError('AES-256-GCM needs a 32-byte key');
  }
  if (nonce.length != 12) {
    throw ArgumentError('nonce must be 12 bytes');
  }
  final box = await _aes.encrypt(
    plain,
    secretKey: SecretKey(key),
    nonce: nonce,
    aad: aad,
  );
  return Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
}

/// AES-256-GCM open. Throws [SycoreCryptoException] on any failure.
///
/// [code] is the SPEC §9 error to report: `resource_open_failed` for payloads
/// and `wrap_open_failed` for key wraps. Both paths fail closed and reveal only
/// that *something* did not authenticate.
Future<Uint8List> aeadOpen({
  required Uint8List key,
  required Uint8List sealed,
  required Uint8List aad,
  required Uint8List nonce,
  String code = 'resource_open_failed',
}) async {
  if (key.length != 32 || nonce.length != 12 || sealed.length < 16) {
    throw SycoreCryptoException(code);
  }
  final split = sealed.length - 16;
  final box = SecretBox(
    sealed.sublist(0, split),
    nonce: nonce,
    mac: Mac(sealed.sublist(split)),
  );
  try {
    final clear = await _aes.decrypt(box, secretKey: SecretKey(key), aad: aad);
    return Uint8List.fromList(clear);
  } on SecretBoxAuthenticationError {
    throw SycoreCryptoException(code);
  } on ArgumentError {
    // A malformed key/nonce that slipped past the checks above still fails
    // closed, and still reports the caller's protocol-level error.
    throw SycoreCryptoException(code);
  }
}

/// A single, generic, non-leaking failure. SPEC.md §9.
class SycoreCryptoException implements Exception {
  const SycoreCryptoException(this.code);

  final String code;

  @override
  String toString() => 'SycoreCryptoException($code)';
}

/// base64url without padding.
String b64u(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

/// Decode base64url, padding optional.
Uint8List unb64u(String s) =>
    Uint8List.fromList(base64Url.decode(base64Url.normalize(s)));

/// SPEC §1 identifiers. `|` is the AAD delimiter and must never appear here.
final RegExp _identifier = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

bool validId(String value) => _identifier.hasMatch(value);

/// Throw [ArgumentError] unless [value] is a SPEC §1 identifier.
///
/// The AAD builders call this so that no caller — including one using
/// `sycore_core` directly rather than through the SDK — can construct an
/// associated-data string whose fields are ambiguous (`a|b` shifting into the
/// next field).
void checkId(String name, String value) {
  if (!validId(value)) {
    throw ArgumentError.value(value, name, r'must match ^[A-Za-z0-9_-]{1,64}$');
  }
}

/// A short, stable, base64url tag derived from a string.
///
/// Used to namespace client-side resource ids without teaching the server what
/// a group is (e.g. `msg_<tag>_<random>` for a SAMAM timeline).
Future<String> shortHash(String value, {int bytes = 8}) async {
  final h = await Sha256().hash(utf8b(value));
  return b64u(h.bytes.sublist(0, bytes));
}

/// Deterministic 32-byte seed from a label, for demos and reproducible
/// fixtures.
///
/// This is **not** a password hash and must never be used to turn a
/// human-memorable string into a production identity seed. Production code
/// uses `randomBytes(32)`.
Future<Uint8List> seedFromLabel(String label) async {
  final h = await Sha256().hash(utf8b('sycore/v1/seed|$label'));
  return Uint8List.fromList(h.bytes);
}

/// ASCII/UTF-8 bytes of a string.
Uint8List utf8b(String s) => Uint8List.fromList(utf8.encode(s));

/// Associated data for every AEAD operation (SPEC.md §3).
///
/// Every field is validated: an invalid identifier would make the `|`-joined
/// string ambiguous, which is exactly the class of bug this function guards
/// against.
///
/// `kind` is validated for shape, not against a fixed list. The wire format
/// defines `resource`, `owner-wrap`, `recipient-wrap` and `group-wrap`, but a
/// caller that uses the core for its own storage may name its own kind (for
/// example a purely local vault). An identifier cannot contain `|`, so a
/// custom kind cannot shift the fields that follow it.
Uint8List aad({
  required String kind,
  required String projectId,
  required String domain,
  required String resourceId,
  required String ownerId,
  required int version,
  String recipientId = '',
}) {
  checkId('kind', kind);
  checkId('projectId', projectId);
  checkId('domain', domain);
  checkId('resourceId', resourceId);
  checkId('ownerId', ownerId);
  if (version < 1) {
    throw ArgumentError.value(version, 'version', 'must be at least 1');
  }
  if (recipientId.isNotEmpty) {
    checkId('recipientId', recipientId);
  }
  return utf8b(
      'sycore/v1|$kind|$projectId|$domain|$resourceId|$ownerId|$version|$recipientId');
}

/// Associated data for a device vault envelope (SPEC.md §3).
Uint8List aadVault(String deviceId) {
  checkId('deviceId', deviceId);
  return utf8b('sycore/v1|vault|$deviceId');
}

/// HKDF context string for recipient key wrapping.
const String infoHosnWrap = 'sycore/v1/hosn/wrap';
