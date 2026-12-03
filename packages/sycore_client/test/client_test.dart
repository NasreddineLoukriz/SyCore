/// End-to-end SDK tests against an in-memory stand-in for the blind server.
///
/// The fake server below implements the same metadata rules as the Python
/// server (owner, wraps, TOFU clearance, optimistic versions) but stores the
/// sealed strings verbatim. Every decryption in these tests happens in the SDK.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sycore_client/sycore_client.dart';
import 'package:sycore_core/sycore_core.dart' as core;
import 'package:test/test.dart';

class FakeServer {
  final Map<String, Map<String, String>> identities = {};
  final Map<String, Map<String, Object?>> rows = {};
  final Map<String, String> policies = {};
  final List<Map<String, Object?>> audit = [];

  http.Client client() => MockClient(_handle);

  static http.Response _json(int status, Object body) => http.Response(
        jsonEncode(body),
        status,
        headers: {'content-type': 'application/json'},
      );

  String? _actor(http.Request r) => r.headers['x-sycore-user'];

  bool _mayRead(Map<String, Object?> row, String? actor) {
    final clearance = policies['${row['project_id']}/${row['domain']}'];
    if (clearance == 'JAHR') return true;
    if (actor != null && actor == row['owner_id']) return true;
    if (actor == null) return false;
    return (row['wraps'] as List)
        .cast<Map<String, dynamic>>()
        .any((w) => w['to'] == actor);
  }

  Map<String, Object?> _meta(Map<String, Object?> row) => {
        'id': row['id'],
        'project_id': row['project_id'],
        'domain': row['domain'],
        'owner_id': row['owner_id'],
        'version': row['version'],
        'readers': [
          for (final w in (row['wraps'] as List))
            (w as Map<String, dynamic>)['to'],
        ],
        'ciphertext_chars': (row['ciphertext'] as String).length,
        'signed': row['signature'] != null,
        'updated_at': '2026-01-01T00:00:00Z',
      };

  Future<http.Response> _handle(http.Request r) async {
    final path = r.url.path;
    final query = r.url.queryParameters;
    final actor = _actor(r);

    if (r.method == 'GET' && path == '/health') {
      return _json(200, {'ok': true, 'stats': <String, Object?>{}});
    }

    if (r.method == 'POST' && path == '/v1/identities') {
      final body = jsonDecode(r.body) as Map<String, dynamic>;
      final id = body['user_id'] as String;
      final existing = identities[id];
      if (existing != null &&
          (existing['dh_pub'] != body['dh_pub'] ||
              existing['sign_pub'] != body['sign_pub'])) {
        return _json(409, {
          'error': {'code': 'key_conflict'}
        });
      }
      identities[id] = {
        'dh_pub': body['dh_pub'] as String,
        'sign_pub': body['sign_pub'] as String,
      };
      audit.add({'actor': id, 'action': 'identity.created', 'id': id});
      return _json(201, {'user_id': id, ...identities[id]!});
    }

    if (r.method == 'GET' && path.startsWith('/v1/identities/')) {
      final id = path.substring('/v1/identities/'.length);
      final found = identities[id];
      if (found == null) {
        return _json(404, {
          'error': {'code': 'not_found'}
        });
      }
      return _json(200, {'user_id': id, ...found});
    }

    if (r.method == 'POST' && path == '/v1/resources') {
      if (actor == null) {
        return _json(401, {
          'error': {'code': 'unauthenticated'}
        });
      }
      final body = jsonDecode(r.body) as Map<String, dynamic>;
      final env = Map<String, Object?>.from(body['envelope'] as Map);
      if (actor != env['owner_id']) {
        return _json(403, {
          'error': {'code': 'not_owner'}
        });
      }
      final key = '${env['project_id']}/${env['domain']}';
      final clearance = body['clearance'] as String;
      final known = policies[key];
      if (known != null && known != clearance) {
        return _json(422, {
          'error': {'code': 'data_poisoning_rejected'}
        });
      }
      policies[key] = clearance;

      final prev = rows[env['id']];
      if (prev != null) {
        if (prev['project_id'] != env['project_id'] ||
            prev['domain'] != env['domain']) {
          return _json(409, {
            'error': {'code': 'id_conflict'}
          });
        }
        if (env['version'] != (prev['version'] as int) + 1) {
          return _json(409, {
            'error': {'code': 'version_conflict'}
          });
        }
      } else if (env['version'] != 1) {
        return _json(409, {
          'error': {'code': 'version_conflict'}
        });
      }
      rows[env['id'] as String] = env;
      audit.add({'actor': actor, 'action': 'resource.put', 'id': env['id']});
      return _json(201, env);
    }

    if (r.method == 'GET' && path == '/v1/resources') {
      final project = query['project_id'];
      final domain = query['domain'];
      final out = <Map<String, Object?>>[];
      for (final row in rows.values) {
        if (row['project_id'] != project) continue;
        if (domain != null && row['domain'] != domain) continue;
        if (!_mayRead(row, actor)) continue;
        out.add(_meta(row));
      }
      return _json(200, {
        'project_id': project,
        'domain': domain,
        'count': out.length,
        'resources': out,
        'policy': domain == null ? null : policies['$project/$domain'],
      });
    }

    if (r.method == 'GET' && path.startsWith('/v1/resources/')) {
      final id = path.substring('/v1/resources/'.length);
      final row = rows[id];
      if (row == null) {
        return _json(404, {
          'error': {'code': 'not_found'}
        });
      }
      if (!_mayRead(row, actor)) {
        audit.add({'actor': actor, 'action': 'read.denied', 'id': id});
        return _json(403, {
          'error': {'code': 'forbidden'}
        });
      }
      return _json(200, row);
    }

    if (r.method == 'GET' && path == '/v1/audit') {
      if (actor == null) {
        return _json(401, {
          'error': {'code': 'unauthenticated'}
        });
      }
      return _json(200, {'count': audit.length, 'entries': audit});
    }

    return _json(404, {
      'error': {'code': 'not_found'}
    });
  }
}

SyCore sdkFor(
  FakeServer fake, {
  VaultStore? store,
  Api? api,
}) =>
    SyCore(
      server: Uri.parse('http://test.invalid'),
      store: store ?? MemoryVaultStore(),
      api: api ?? Api(Uri.parse('http://test.invalid'), client: fake.client()),
    );

Future<void> register(
  FakeServer fake,
  String userId, {
  String password = 'correct horse',
  String device = 'laptop',
}) async {
  final sdk = sdkFor(fake);
  await sdk.register(userId: userId, password: password, deviceId: device);
  sdk.close();
}

void main() {
  late FakeServer fake;
  late MemoryVaultStore aliStore;
  late SyCore ali;
  late SyCore sara;

  setUp(() async {
    fake = FakeServer();
    aliStore = MemoryVaultStore();
    ali = sdkFor(fake, store: aliStore);
    sara = sdkFor(fake);
    await ali.register(
        userId: 'usr_ali', password: 'ali-pass', deviceId: 'laptop');
    await sara.register(
        userId: 'usr_sara', password: 'sara-pass', deviceId: 'phone');
  });

  tearDown(() {
    ali.close();
    sara.close();
  });

  test('register, login, wrong password, and device envelopes', () async {
    expect(ali.me!.userId, 'usr_ali');
    expect(await ali.devices(), ['laptop']);
    expect(await ali.vault.devices(), ['laptop']);

    await ali.addDevice(deviceId: 'phone', password: 'phone-pass');
    expect(await ali.vault.devices(), ['laptop', 'phone']);

    final phone = sdkFor(fake, store: aliStore);
    final account = await phone.login(
        userId: 'usr_ali', password: 'phone-pass', deviceId: 'phone');
    expect(account.vaultKey, orderedEquals(ali.me!.vaultKey));
    expect(account.fingerprint, ali.me!.fingerprint);

    expect(
      () =>
          phone.login(userId: 'usr_ali', password: 'wrong', deviceId: 'laptop'),
      throwsA(isA<SycoreException>()
          .having((e) => e.code, 'code', 'wrong_password')),
    );
    phone.close();
  });

  test('login reads the Argon2 parameters stored in the envelope', () async {
    final store = MemoryVaultStore();
    final password = 'non-default-params';
    final seed = core.randomBytes(32);
    final vaultKey = core.randomBytes(32);
    final vault = await core.Vault.create(
      password: password,
      deviceId: 'odd',
      vk: vaultKey,
      params: const core.Argon2Params(t: 1, m: 1024, p: 1),
    );
    final identity = await core.Identity.create('usr_ali', seed: seed);
    fake.identities['usr_ali'] = {
      'dh_pub': core.b64u(await identity.dhPublic()),
      'sign_pub': core.b64u(await identity.signingPublic()),
    };

    final nonce = core.randomBytes(12);
    final sealed = await core.aeadSeal(
      key: vaultKey,
      plain: seed,
      aad: core.utf8b('sycore/v1|local|usr_ali|identity'),
      nonce: nonce,
    );
    await store.write('accounts/usr_ali@odd', {
      'v': 1,
      'user_id': 'usr_ali',
      'device_id': 'odd',
      'vault': vault.toJson(),
      'identity_seed': {'nonce': core.b64u(nonce), 'ct': core.b64u(sealed)},
      'created_at': '2026-01-01T00:00:00Z',
    });

    final sdk = sdkFor(fake, store: store);
    final account =
        await sdk.login(userId: 'usr_ali', password: password, deviceId: 'odd');
    expect(account.vaultKey, vaultKey);
    sdk.close();
  });

  test('HOSN: owner and one recipient, nobody else', () async {
    final env = await ali.hosn.send(
      to: 'usr_sara',
      project: 'prj',
      domain: 'health',
      text: 'Surgery at 8:30',
    );
    expect(env.readerCount, 2);

    final inbox = await sara.hosn.inbox(project: 'prj', domain: 'health');
    expect(inbox.map((m) => m.id), contains(env.id));
    expect(await sara.hosn.open(env.id), 'Surgery at 8:30');
    expect(await ali.hosn.open(env.id), 'Surgery at 8:30');

    final mona = sdkFor(fake);
    await mona.register(userId: 'usr_mona', password: 'mona-pass');
    expect(
      () => mona.hosn.open(env.id),
      throwsA(
          isA<SycoreApiException>().having((e) => e.code, 'code', 'forbidden')),
    );
    mona.close();
  });

  test('SAMAM: group timeline is isolated from another group', () async {
    await ali.samam.create(
      id: 'g_one',
      project: 'prj',
      domain: 'money',
      members: ['usr_sara'],
    );
    await ali.samam.create(
      id: 'g_two',
      project: 'prj',
      domain: 'money',
      members: ['usr_sara'],
    );

    final one = await ali.samam.post(groupId: 'g_one', text: 'budget');
    final two = await ali.samam.post(groupId: 'g_two', text: 'salary');

    final timeline = await ali.samam.timeline('g_one');
    expect(timeline.map((m) => m.id), [one.id]);
    expect(timeline.map((m) => m.id), isNot(contains(two.id)));
  });

  test('SAMAM: rotation keeps history and blocks the future', () async {
    await ali.samam.create(
      id: 'g_rot',
      project: 'prj',
      domain: 'money',
      members: ['usr_sara'],
    );
    final before = await ali.samam.post(groupId: 'g_rot', text: 'january');
    expect(await sara.samam.open(before.id), 'january');

    await ali.samam.removeMember('g_rot', 'usr_sara');
    final after = await ali.samam.post(groupId: 'g_rot', text: 'february');

    expect(await sara.samam.open(before.id), 'january');
    expect(
      () => sara.samam.open(after.id),
      throwsA(
          isA<SycoreApiException>().having((e) => e.code, 'code', 'forbidden')),
    );
  });

  test('JAHR: anonymous read, directory verification, forgery fails', () async {
    final env = await ali.jahr.publish(
      project: 'prj',
      domain: 'news',
      text: 'the bridge opens tomorrow',
    );

    final anon = sdkFor(fake);
    expect(await anon.jahr.read(env.id), 'the bridge opens tomorrow');
    expect((await anon.jahr.verify(env.id)).verified, isTrue);
    expect((await anon.jahr.verify(env.id)).reason, 'ok');
    anon.close();

    final eve = await core.Identity.create('usr_ali');
    final forged = await core.publishPublic(
      projectId: 'prj',
      domain: 'news',
      resourceId: 'post_forged',
      ownerId: 'usr_ali',
      owner: eve,
      content: core.utf8b('the bridge is closed'),
    );
    final directory = core.IdentityDirectory();
    await directory.register(ali.me!.identity);
    expect(
      await core.verifyPublic(
        envelope: forged,
        content: core.utf8b('the bridge is closed'),
        directory: directory,
      ),
      isFalse,
    );
  });

  test('identifiers are validated before a request is sent', () async {
    expect(
      () => ali.register(userId: 'bad|id', password: 'x'),
      throwsA(
          isA<SycoreException>().having((e) => e.code, 'code', 'invalid_id')),
    );
    expect(
      () => ali.hosn
          .send(to: 'bad id', project: 'prj', domain: 'health', text: 'x'),
      throwsA(
          isA<SycoreException>().having((e) => e.code, 'code', 'invalid_id')),
    );
  });

  test('the audit view is authenticated', () async {
    expect(
      () => sdkFor(fake).operator.audit(),
      throwsA(isA<SycoreApiException>()
          .having((e) => e.code, 'code', 'unauthenticated')),
    );
    final entries = await ali.operator.audit();
    expect(entries, isNotEmpty);
  });

  test('a writer cannot claim a sender id with a different key', () async {
    final env = await ali.hosn.send(
      to: 'usr_sara',
      project: 'prj',
      domain: 'health',
      text: 'trust me',
    );

    final eve = await core.Identity.create('usr_eve');
    final row = fake.rows[env.id]!;
    final wraps = (row['wraps'] as List).cast<Map<String, dynamic>>();
    for (final w in wraps) {
      if (w['to'] == 'usr_sara') {
        w['epk'] = core.b64u(await eve.dhPublic());
      }
    }

    expect(
      () => sara.hosn.open(env.id),
      throwsA(isA<SycoreException>()
          .having((e) => e.code, 'code', 'sender_mismatch')),
    );
  });

  test('JAHR readVerified refuses a forged signature', () async {
    final env = await ali.jahr.publish(
      project: 'prj',
      domain: 'news',
      text: 'the bridge opens tomorrow',
    );

    final anon = sdkFor(fake);
    expect(await anon.jahr.readVerified(env.id), 'the bridge opens tomorrow');

    final eve = await core.Identity.create('usr_eve');
    final forged = await core.publishPublic(
      projectId: 'prj',
      domain: 'news',
      resourceId: 'post_forged',
      ownerId: 'usr_ali',
      owner: eve,
      content: core.utf8b('the bridge is closed'),
    );
    fake.rows['post_forged'] = forged.toJson();

    expect(
      () => anon.jahr.readVerified('post_forged'),
      throwsA(isA<SycoreException>()
          .having((e) => e.code, 'code', 'signature_invalid')),
    );
    anon.close();
  });

  test('a failed identity publish leaves a recoverable local vault', () async {
    final store = MemoryVaultStore();
    var failPublish = true;
    final flaky = Api(
      Uri.parse('http://test.invalid'),
      client: MockClient((r) async {
        if (r.method == 'POST' &&
            r.url.path == '/v1/identities' &&
            failPublish) {
          failPublish = false;
          return http.Response(
            jsonEncode({
              'error': {'code': 'temporarily_unavailable'}
            }),
            503,
          );
        }
        return fake._handle(r);
      }),
    );

    final sdk = sdkFor(fake, store: store, api: flaky);
    await expectLater(
      sdk.register(userId: 'usr_new', password: 'new-pass'),
      throwsA(isA<SycoreException>()
          .having((e) => e.code, 'code', 'registration_incomplete')),
    );
    expect(await store.read('accounts/usr_new@laptop'), isNotNull);

    final account = await sdk.login(userId: 'usr_new', password: 'new-pass');
    expect(account.userId, 'usr_new');
    sdk.close();
  });

  test('a vault with hostile Argon2 parameters is refused', () async {
    final store = MemoryVaultStore();
    await store.write('accounts/usr_ali@bad', {
      'v': 1,
      'user_id': 'usr_ali',
      'device_id': 'bad',
      'vault': {
        'v': 1,
        'device_id': 'bad',
        'kdf': {
          'alg': 'argon2id',
          'v': 19,
          't': 3,
          'm': 1,
          'p': 4,
          'salt': core.b64u(core.randomBytes(16)),
        },
        'nonce': core.b64u(core.randomBytes(12)),
        'wrapped_vk': core.b64u(core.randomBytes(48)),
      },
      'identity_seed': {
        'nonce': core.b64u(core.randomBytes(12)),
        'ct': core.b64u(core.randomBytes(32)),
      },
    });

    final sdk = sdkFor(fake, store: store);
    await expectLater(
      sdk.login(userId: 'usr_ali', password: 'x', deviceId: 'bad'),
      throwsA(isA<SycoreException>()
          .having((e) => e.code, 'code', 'invalid_vault')),
    );
    sdk.close();
  });
}
