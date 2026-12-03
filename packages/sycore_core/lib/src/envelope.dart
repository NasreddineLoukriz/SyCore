/// The one envelope shape every engine produces (SPEC.md §5-§6).
///
/// The server only ever sees a sealed blob, a nonce, and a list of wrapped
/// keys. It never derives a key.
library;

import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'crypto.dart';
import 'identity.dart';
import 'model.dart';

export 'model.dart';

/// Decode untrusted base64url, mapping a malformed blob to [code].
Uint8List _b64(String value, String code) {
  try {
    return unb64u(value);
  } catch (_) {
    throw SycoreCryptoException(code);
  }
}

/// Build AAD from server-supplied fields, mapping an invalid identifier to the
/// protocol-level error instead of leaking an [ArgumentError].
Uint8List _aad(String code, Uint8List Function() build) {
  try {
    return build();
  } on ArgumentError {
    throw SycoreCryptoException(code);
  }
}

/// Find exactly the wrap this caller is entitled to. A missing or mislabelled
/// wrap is a refusal, never a `StateError`.
WrappedKey _wrapFor(Envelope env, String to, String kind) {
  for (final w in env.wraps) {
    if (w.to == to && w.kind == kind) return w;
  }
  throw const SycoreCryptoException('wrap_open_failed');
}

/// Build a [Recipient] from an [Identity].
Future<Recipient> recipientOf(Identity identity) async =>
    Recipient(identity.id, await identity.dhPublic());

/// Build an envelope.
///
/// `recipients` is empty for the vault, has one entry for HOSN, N entries for
/// SAMAM. There is no separate code path: the engine **is** the wrap count.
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
  Uint8List? contentKey,
  Uint8List? nonceContent,
  Uint8List? nonceOwner,
  Map<String, Uint8List> recipientNonces = const {},
}) async {
  checkId('projectId', projectId);
  checkId('domain', domain);
  checkId('resourceId', resourceId);
  checkId('ownerId', ownerId);
  if (version < 1) {
    throw ArgumentError.value(version, 'version', 'must be at least 1');
  }
  for (final r in recipients) {
    checkId('recipient', r.id);
  }
  final ck = contentKey ?? randomBytes(32);
  final nCt = nonceContent ?? randomBytes(12);
  final ownerPub = await owner.dhPublic();

  final ciphertext = await aeadSeal(
    key: ck,
    plain: plaintext,
    aad: aad(
      kind: 'resource',
      projectId: projectId,
      domain: domain,
      resourceId: resourceId,
      ownerId: ownerId,
      version: version,
    ),
    nonce: nCt,
  );

  final wraps = <WrappedKey>[];

  // Owner wrap — this is the vault. It is why a new device can read everything
  // the user ever wrote.
  final nOwner = nonceOwner ?? randomBytes(12);
  final ctOwner = await aeadSeal(
    key: vaultKey,
    plain: ck,
    aad: aad(
      kind: 'owner-wrap',
      projectId: projectId,
      domain: domain,
      resourceId: resourceId,
      ownerId: ownerId,
      version: version,
    ),
    nonce: nOwner,
  );
  wraps.add(WrappedKey(
    to: ownerId,
    kind: 'owner',
    epk: b64u(ownerPub),
    nonce: b64u(nOwner),
    ct: b64u(ctOwner),
  ));

  for (final r in recipients) {
    // The owner already has an `owner` wrap. A member list that includes the
    // owner must not add a second, X25519 copy of the same key: the engine is
    // "1 + N readers", not "1 + N + 1".
    if (r.id == ownerId) continue;
    final shared = await X25519().sharedSecretKey(
      keyPair: owner.dh,
      remotePublicKey: SimplePublicKey(r.dhPublic, type: KeyPairType.x25519),
    );
    final ikm = Uint8List.fromList(await shared.extractBytes());
    final kWrap = await hkdf(
      ikm: ikm,
      salt: Uint8List.fromList([...ownerPub, ...r.dhPublic]),
      info: infoHosnWrap,
    );
    final n = recipientNonces[r.id] ?? randomBytes(12);
    final ct = await aeadSeal(
      key: kWrap,
      plain: ck,
      aad: aad(
        kind: 'recipient-wrap',
        projectId: projectId,
        domain: domain,
        resourceId: resourceId,
        ownerId: ownerId,
        version: version,
        recipientId: r.id,
      ),
      nonce: n,
    );
    wraps.add(WrappedKey(
      to: r.id,
      kind: 'recipient',
      epk: b64u(ownerPub),
      nonce: b64u(n),
      ct: b64u(ct),
    ));
  }

  return Envelope(
    id: resourceId,
    projectId: projectId,
    domain: domain,
    ownerId: ownerId,
    version: version,
    nonce: b64u(nCt),
    ciphertext: b64u(ciphertext),
    wraps: wraps,
  );
}

/// Recover the content key as the owner, using the vault key.
Future<Uint8List> contentKeyAsOwner(Envelope env, Uint8List vaultKey) async {
  final w = _wrapFor(env, env.ownerId, 'owner');
  return aeadOpen(
    key: vaultKey,
    sealed: _b64(w.ct, 'wrap_open_failed'),
    aad: _aad(
      'wrap_open_failed',
      () => aad(
        kind: 'owner-wrap',
        projectId: env.projectId,
        domain: env.domain,
        resourceId: env.id,
        ownerId: env.ownerId,
        version: env.version,
      ),
    ),
    nonce: _b64(w.nonce, 'wrap_open_failed'),
    code: 'wrap_open_failed',
  );
}

/// Recover the content key as a recipient.
Future<Uint8List> contentKeyAsRecipient(Envelope env, Identity me) async {
  final w = _wrapFor(env, me.id, 'recipient');
  final epk = _b64(w.epk, 'wrap_open_failed');
  if (epk.length != 32) {
    throw const SycoreCryptoException('wrap_open_failed');
  }
  final shared = await X25519().sharedSecretKey(
    keyPair: me.dh,
    remotePublicKey: SimplePublicKey(epk, type: KeyPairType.x25519),
  );
  final ikm = Uint8List.fromList(await shared.extractBytes());
  final myPub = await me.dhPublic();
  final kWrap = await hkdf(
    ikm: ikm,
    salt: Uint8List.fromList([...epk, ...myPub]),
    info: infoHosnWrap,
  );
  return aeadOpen(
    key: kWrap,
    sealed: _b64(w.ct, 'wrap_open_failed'),
    aad: _aad(
      'wrap_open_failed',
      () => aad(
        kind: 'recipient-wrap',
        projectId: env.projectId,
        domain: env.domain,
        resourceId: env.id,
        ownerId: env.ownerId,
        version: env.version,
        recipientId: me.id,
      ),
    ),
    nonce: _b64(w.nonce, 'wrap_open_failed'),
    code: 'wrap_open_failed',
  );
}

/// Open the payload with a content key. AAD binds it to this exact row.
Future<Uint8List> openContent(Envelope env, Uint8List contentKey) => aeadOpen(
      key: contentKey,
      sealed: _b64(env.ciphertext, 'resource_open_failed'),
      aad: _aad(
        'resource_open_failed',
        () => aad(
          kind: 'resource',
          projectId: env.projectId,
          domain: env.domain,
          resourceId: env.id,
          ownerId: env.ownerId,
          version: env.version,
        ),
      ),
      nonce: _b64(env.nonce, 'resource_open_failed'),
    );

/// Owner path in one call.
Future<Uint8List> openAsOwner(Envelope env, Uint8List vaultKey) async =>
    openContent(env, await contentKeyAsOwner(env, vaultKey));

/// Recipient path in one call.
Future<Uint8List> openAsRecipient(Envelope env, Identity me) async =>
    openContent(env, await contentKeyAsRecipient(env, me));
