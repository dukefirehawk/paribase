import 'dart:convert';
import 'dart:io';

import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:paribase_server/src/auth/auth.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late String keyFile;

  setUpAll(() {
    directory = Directory.systemTemp.createTempSync('paribase_auth_config');
    keyFile = '${directory.path}/key.json';
    File(keyFile).writeAsStringSync(
      jsonEncode(OpenIdSigningKey.generate(keyId: 'k1').toJson()),
    );
  });

  tearDownAll(() => directory.deleteSync(recursive: true));

  Map<String, Object?> configuration(Map<String, Object?> auth) => {
    'auth': {
      'enabled': true,
      'api_keys': ['api'],
      'signing_keys': [keyFile],
      ...auth,
    },
  };

  test('is off without enabled', () {
    expect(AuthConfig.fromConfiguration({}).enabled, isFalse);
  });

  test('reads the auth section', () {
    var config = AuthConfig.fromConfiguration(
      configuration({
        'project_id': 'demo',
        'issuer': 'https://auth.example.com',
        'sign_in_methods': ['password', 'custom_token'],
        'password_min_length': 8,
        'custom_token_keys': {
          'backend': {'hs256_secret': 's' * 32},
        },
        'admin_keys': ['admin'],
        'rate_limits': {'sign_in_per_ip_per_minute': 5},
      }),
      environment: const {},
    );
    expect(config.enabled, isTrue);
    expect(config.projectId, 'demo');
    expect(config.issuer, 'https://auth.example.com');
    expect(config.apiKeys, {'api'});
    expect(config.signingKeys.single.keyId, 'k1');
    expect(config.enabledSignInMethods, {'password', 'custom_token'});
    expect(config.passwordMinLength, 8);
    expect(config.customTokenKeys.keys, ['backend']);
    expect(config.adminKeys, {'admin'});
    expect(config.rateLimits.signInPerIpPerMinute, 5);
    expect(config.requireHttps, isFalse);
  });

  test('takes secrets from the environment', () {
    var config = AuthConfig.fromConfiguration(
      configuration({'signing_keys': <String>[]}),
      environment: {
        'PARIBASE_AUTH_SIGNING_KEYS': keyFile,
        'PARIBASE_AUTH_ADMIN_KEYS': 'a1, a2',
      },
    );
    expect(config.signingKeys.single.keyId, 'k1');
    expect(config.adminKeys, {'a1', 'a2'});
  });

  test('requires HTTPS in production', () {
    expect(
      AuthConfig.fromConfiguration(
        configuration({}),
        production: true,
        environment: const {},
      ).requireHttps,
      isTrue,
    );
  });

  test('refuses invalid settings', () {
    for (var auth in <Map<String, Object?>>[
      {'signing_keys': <String>[]},
      {'api_keys': <String>[]},
      {
        'sign_in_methods': ['password', 'phone'],
      },
      {
        'rate_limits': {'trusted_proxies': 0},
      },
      {
        'custom_token_keys': {
          'backend': {'hs256_secret': 'short'},
        },
      },
    ]) {
      expect(
        () => AuthConfig.fromConfiguration(
          configuration(auth),
          environment: const {},
        ),
        throwsArgumentError,
        reason: '$auth',
      );
    }
  });
}
