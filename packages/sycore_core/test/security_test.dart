/// Security regression tests for the primitives, AAD construction and the
/// fail-closed paths. These complement `conformance_test.dart`: that file proves
/// the happy path matches the vectors, this one proves malformed input is
/// refused with the right protocol error.
library;

import 'package:sycore_core/sycore_core.dart';
import 'package:test/test.dart';

Matcher cryptoCode(String code) =>
    isA<SycoreCryptoException>().having((e) => e.code, 'code', code);

Future<Envelope> hosn(Identity owner, Identity recipient,
        {int version = 1}) async =>
    seal(
      projectId: 'prj',
      domain: 'health',
      resourceId: 'res_1',
      ownerId: owner.id,
      vaultKey: randomBytes(32),
      owner: owner,
      plaintext: utf8b('hello'),
      version: version,
      recipients: [await recipientOf(recipient)],
    );

void main() {
  group('identifiers and AAD', () {
    test('validId matches the SPEC §1 alphabet exactly', () {
      expect(validId('a'), isTrue);
      expect(validId('A-Z_09'), isTrue);
      expect(validId('a' * 64), isTrue);
      expect(validId('a' * 65), isFalse);
      expect(validId('a|b'), isFalse);
      expect(validId('a b'), isFalse);
      expect(validId('a/b'), isFalse);
      expect(validId('a\n'), isFalse);
      expect(validId(''), isFalse);
    });

    test('aad refuses an identifier that would shift the fields', () {
      expect(
        () => aad(
          kind: 'resource',
          projectId: 'p|q',
          domain: 'd',
          resourceId: 'r',
          ownerId: 'o',
          version: 1,
        ),
        throwsArgumentError,
      );
      expect(
        () => aad(
          kind: 'resource',
          projectId: 'p',
          domain: 'd',
          resourceId: 'r',
          ownerId: 'o',
          version: 0,
        ),
        throwsArgumentError,
      );
      expect(
        () => aad(
          kind: 'not|a-kind',
          projectId: 'p',
          domain: 'd',
          resourceId: 'r',
          ownerId: 'o',
          version: 1,
        ),
        throwsArgumentError,
      );
      // A custom kind is allowed as long as it is an identifier: it cannot
      // contain `|`, so it cannot shift the fields that follow it. SyStep's
      // local vault uses `local_vault`.
      expect(
        aad(
          kind: 'local_vault',
          projectId: 'p',
          domain: 'd',
          resourceId: 'r',
          ownerId: 'o',
          version: 1,
        ),
        isNotEmpty,
      );
    });

    test('aadVault refuses an invalid device id', () {
      expect(() => aadVault('dev|1'), throwsArgumentError);
      expect(() => aadVault('dev_1'), returnsNormally);
    });

    test('seal refuses invalid coordinates before producing a row', () async {
      final id = await Identity.create('alice');
      await expectLater(
        seal(
          projectId: 'p|q',
          domain: 'd',
          resourceId: 'r',
          ownerId: 'alice',
          vaultKey: randomBytes(32),
          owner: id,
          plaintext: utf8b('x'),
        ),
        throwsArgumentError,
      );
    });
  });

  group('envelope opening fails closed', () {
    test('a missing wrap is wrap_open_failed, not StateError', () async {
      final alice = await Identity.create('alice');
      final bob = await Identity.create('bob');
      final carol = await Identity.create('carol');
      final env = await hosn(alice, bob);

      await expectLater(
        openAsRecipient(env, carol),
        throwsA(cryptoCode('wrap_open_failed')),
      );
    });

    test('a tampered recipient wrap is wrap_open_failed', () async {
      final alice = await Identity.create('alice');
      final bob = await Identity.create('bob');
      final env = await hosn(alice, bob);

      final tampered = Envelope(
        id: env.id,
        projectId: env.projectId,
        domain: env.domain,
        ownerId: env.ownerId,
        version: env.version,
        nonce: env.nonce,
        ciphertext: env.ciphertext,
        wraps: [
          for (final w in env.wraps)
            if (w.to == 'bob')
              WrappedKey(
                to: w.to,
                kind: w.kind,
                epk: w.epk,
                nonce: w.nonce,
                ct: b64u(randomBytes(48)),
              )
            else
              w,
        ],
      );

      await expectLater(
        openAsRecipient(tampered, bob),
        throwsA(cryptoCode('wrap_open_failed')),
      );
    });

    test('a tampered payload is resource_open_failed', () async {
      final alice = await Identity.create('alice');
      final bob = await Identity.create('bob');
      final env = await hosn(alice, bob);

      await expectLater(
        openContent(env, randomBytes(32)),
        throwsA(cryptoCode('resource_open_failed')),
      );
    });

    test('a malformed nonce is refused with the caller code', () async {
      await expectLater(
        aeadOpen(
          key: randomBytes(32),
          sealed: randomBytes(48),
          aad: utf8b('aad'),
          nonce: randomBytes(11),
          code: 'wrap_open_failed',
        ),
        throwsA(cryptoCode('wrap_open_failed')),
      );
    });
  });

  group('Argon2 and vault bounds', () {
    test('out-of-range parameters are refused', () {
      for (final p in <Argon2Params>[
        const Argon2Params(t: 0),
        const Argon2Params(t: 65),
        const Argon2Params(m: 512),
        const Argon2Params(m: 1048577),
        const Argon2Params(p: 0),
        const Argon2Params(p: 65),
      ]) {
        expect(p.validate, throwsArgumentError, reason: '$p');
      }
      expect(const Argon2Params().validate, returnsNormally);
    });

    test('a vault refuses a non-12-byte nonce', () {
      expect(
        () => Vault(
          deviceId: 'laptop',
          salt: randomBytes(16),
          nonce: randomBytes(11),
          wrappedVk: randomBytes(48),
        ),
        throwsArgumentError,
      );
    });

    test('a wrong password is a single generic failure', () async {
      final vk = randomBytes(32);
      final vault =
          await Vault.create(password: 'right', deviceId: 'laptop', vk: vk);
      await expectLater(
        vault.unlock('wrong'),
        throwsA(cryptoCode('vault_unlock_failed')),
      );
    });

    test('an identity seed must be exactly 32 bytes', () async {
      await expectLater(
        Identity.create('alice', seed: randomBytes(16)),
        throwsArgumentError,
      );
    });
  });

  group('JAHR verification', () {
    test('a malformed signature returns false, not an exception', () async {
      final alice = await Identity.create('alice');
      final content = utf8b('public');
      final env = await publishPublic(
        projectId: 'prj',
        domain: 'news',
        resourceId: 'post_1',
        ownerId: 'alice',
        owner: alice,
        content: content,
      );
      final forged = Envelope(
        id: env.id,
        projectId: env.projectId,
        domain: env.domain,
        ownerId: env.ownerId,
        version: env.version,
        nonce: env.nonce,
        ciphertext: env.ciphertext,
        wraps: env.wraps,
        signature: '!!!!',
      );
      final directory = IdentityDirectory();
      await directory.register(alice);

      expect(
        await verifyPublic(
            envelope: forged, content: content, directory: directory),
        isFalse,
      );
    });

    test('a malformed directory key is refused at registration', () {
      final directory = IdentityDirectory();
      expect(
        () => directory.registerPublic('alice', utf8b('short'), utf8b('short')),
        throwsArgumentError,
      );
    });

    test('the payload-key helper is insecure, verifyPublic is not', () async {
      final alice = await Identity.create('alice');
      final eve = await Identity.create('eve');
      final content = utf8b('the bridge is closed');
      final forged = await publishPublic(
        projectId: 'prj',
        domain: 'news',
        resourceId: 'post_forged',
        ownerId: 'alice',
        owner: eve,
        content: content,
      );

      final directory = IdentityDirectory();
      await directory.register(alice);
      expect(
        await verifyPublic(
            envelope: forged, content: content, directory: directory),
        isFalse,
      );
      expect(
        await insecureVerifyWithPayloadKey(
          envelope: forged,
          content: content,
          attackerPublicKey: await eve.signingPublic(),
        ),
        isTrue,
      );
    });
  });
}
