/// Identities and the public key directory.
library;

import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'crypto.dart';

/// A user's device-held key material: X25519 (key agreement) + Ed25519 (signing).
class Identity {
  Identity._(this.id, this.dh, this.signing);

  /// Wrap existing key pairs. Used by conformance tests and by callers that
  /// load keys from a platform keystore.
  factory Identity.fromKeyPairs(
    String id, {
    required SimpleKeyPair dh,
    required SimpleKeyPair signing,
  }) {
    checkId('id', id);
    return Identity._(id, dh, signing);
  }

  final String id;
  final SimpleKeyPair dh;
  final SimpleKeyPair signing;

  /// Deterministic when [seed] is given, random otherwise.
  ///
  /// A supplied seed MUST be 32 bytes. It is expanded with domain-separated
  /// SHA-256 labels, so the same seed always yields the same X25519 and
  /// Ed25519 key pairs.
  static Future<Identity> create(String id, {Uint8List? seed}) async {
    checkId('id', id);
    if (seed != null && seed.length != 32) {
      throw ArgumentError.value(seed, 'seed', 'must be exactly 32 bytes');
    }
    final base = seed ?? randomBytes(32);
    final dhSeed = await _label(base, ':dh');
    final signSeed = await _label(base, ':sign');
    return Identity._(
      id,
      await X25519().newKeyPairFromSeed(dhSeed),
      await Ed25519().newKeyPairFromSeed(signSeed),
    );
  }

  static Future<Uint8List> _label(Uint8List seed, String label) async {
    final h = await Sha256().hash([...seed, ...utf8b(label)]);
    return Uint8List.fromList(h.bytes);
  }

  Future<Uint8List> dhPublic() async =>
      Uint8List.fromList((await dh.extractPublicKey()).bytes);

  Future<Uint8List> signingPublic() async =>
      Uint8List.fromList((await signing.extractPublicKey()).bytes);

  /// Short human-readable fingerprint of the signing key.
  Future<String> fingerprint() async {
    final pub = await signingPublic();
    final h = await Sha256().hash(pub);
    return b64u(h.bytes.sublist(0, 9));
  }
}

/// The **trusted** source of public keys.
///
/// A verifier must never take a public key from the payload it is verifying —
/// otherwise anyone can sign their own content with their own key and pass.
/// This directory is the answer: it is populated out of band (in production by
/// a signed JAHR entry, see SPEC.md §7).
class IdentityDirectory {
  final Map<String, Uint8List> _dh = {};
  final Map<String, Uint8List> _signing = {};

  /// Register raw public keys, e.g. recovered from the server's directory.
  ///
  /// The bytes are *not* trusted because they came from the network; they are
  /// trusted because JAHR signs them (SPEC §7). This method exists so callers
  /// can pin a known key and never take one from the payload they verify.
  ///
  /// Both keys MUST be 32 bytes. A malformed directory entry is a refusal, not
  /// a crash: [verifyPublic] catches the [ArgumentError] and returns `false`.
  void registerPublic(String id, Uint8List dhPub, Uint8List signingPub) {
    checkId('id', id);
    if (dhPub.length != 32) {
      throw ArgumentError.value(dhPub, 'dhPub', 'must be 32 bytes');
    }
    if (signingPub.length != 32) {
      throw ArgumentError.value(signingPub, 'signingPub', 'must be 32 bytes');
    }
    _dh[id] = dhPub;
    _signing[id] = signingPub;
  }

  Future<void> register(Identity identity) async {
    _dh[identity.id] = await identity.dhPublic();
    _signing[identity.id] = await identity.signingPublic();
  }

  Uint8List dhKeyOf(String id) {
    final k = _dh[id];
    if (k == null) throw StateError('unknown identity: $id');
    return k;
  }

  Uint8List signingKeyOf(String id) {
    final k = _signing[id];
    if (k == null) throw StateError('unknown identity: $id');
    return k;
  }

  bool contains(String id) => _dh.containsKey(id);
}
