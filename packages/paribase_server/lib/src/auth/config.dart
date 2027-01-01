import 'dart:convert';
import 'dart:io';

import 'package:angel3_oidc_server/angel3_oidc_server.dart';
import 'package:hashlib/hashlib.dart' show Argon2Security;

import 'email.dart';
import 'passwords.dart';
import 'providers.dart';

/// The sign-in methods of `auth.sign_in_methods`.
const signInMethods = {'password', 'anonymous', 'custom_token', 'email_link'};

/// A key that signs custom tokens: an HS256 secret, or an RS256 public key
/// (see `docs/auth-spec.md`, 3.4).
class CustomTokenKey {
  final List<int>? hs256Secret;
  final Map<String, dynamic>? rs256PublicJwk;

  const CustomTokenKey.hs256(List<int> secret)
    : hs256Secret = secret,
      rs256PublicJwk = null;

  const CustomTokenKey.rs256(Map<String, dynamic> publicJwk)
    : hs256Secret = null,
      rs256PublicJwk = publicJwk;
}

/// The limits of `auth.rate_limits`.
class RateLimits {
  final int signInPerIpPerMinute;
  final int signUpPerIpPerHour;
  final int failedSignInsPerEmailPerHour;
  final int sendOobCodePerEmailPerHour;
  final int sendOobCodePerIpPerHour;

  /// Whether the client's IP is that of `X-Forwarded-For`, as behind a proxy.
  /// Without one, a client could send any IP in it.
  final bool trustForwardedFor;

  /// The number of proxies in front of the server, each of which adds the IP
  /// it was called from to the end of `X-Forwarded-For`. The client's is the
  /// one the first of them added: those before it came with the request, and
  /// can be anything.
  final int trustedProxies;

  const RateLimits({
    this.signInPerIpPerMinute = 20,
    this.signUpPerIpPerHour = 20,
    this.failedSignInsPerEmailPerHour = 10,
    this.sendOobCodePerEmailPerHour = 5,
    this.sendOobCodePerIpPerHour = 20,
    this.trustForwardedFor = false,
    this.trustedProxies = 1,
  });
}

/// The `auth` section of the configuration (see `docs/auth-spec.md`, 6).
class AuthConfig {
  final bool enabled;
  final String projectId;
  final String issuer;
  final Set<String> apiKeys;
  final Set<String> allowedOrigins;

  /// The keys that sign ID tokens: the first signs, all verify.
  final List<OpenIdSigningKey> signingKeys;
  final Duration idTokenLifetime;
  final Set<String> enabledSignInMethods;
  final int passwordMinLength;
  final Argon2Security passwordSecurity;

  /// The keys of custom tokens, by the `iss` they are for.
  final Map<String, CustomTokenKey> customTokenKeys;
  final Set<String> adminKeys;
  final RateLimits rateLimits;

  /// Whether requests that did not come over HTTPS are refused.
  final bool requireHttps;

  /// The emails of password resets, email verification and email links, or
  /// `null` if they are not configured, when those endpoints answer
  /// `OPERATION_NOT_ALLOWED`.
  final EmailConfig? email;

  /// The identity providers of `auth.providers`, by id, which users can sign
  /// in with (see `docs/auth-spec.md`, 5.13).
  final Map<String, IdentityProvider> providers;

  AuthConfig({
    this.enabled = true,
    this.projectId = 'paribase',
    this.issuer = 'http://localhost:3000',
    required this.apiKeys,
    this.allowedOrigins = const {},
    required this.signingKeys,
    this.idTokenLifetime = const Duration(hours: 1),
    this.enabledSignInMethods = const {'password', 'anonymous'},
    this.passwordMinLength = 6,
    this.passwordSecurity = defaultPasswordSecurity,
    this.customTokenKeys = const {},
    this.adminKeys = const {},
    this.rateLimits = const RateLimits(),
    this.requireHttps = false,
    this.email,
    this.providers = const {},
  }) {
    if (enabled && signingKeys.isEmpty) {
      throw ArgumentError('auth.signing_keys must name at least one key.');
    }
    if (enabled && apiKeys.isEmpty) {
      throw ArgumentError('auth.api_keys must have at least one key.');
    }
  }

  /// The `auth` section of [configuration]. The environment variables
  /// `PARIBASE_AUTH_SIGNING_KEYS` and `PARIBASE_AUTH_ADMIN_KEYS`, lists
  /// separated by commas, override `signing_keys` and `admin_keys`, so that
  /// secrets need not be kept in `config/`.
  ///
  /// Signing keys are files of private JSON Web Keys, as `bin/keys.dart`
  /// makes them.
  factory AuthConfig.fromConfiguration(
    Map configuration, {
    bool production = false,
    Map<String, String>? environment,
  }) {
    environment ??= Platform.environment;
    var config = configuration['auth'] as Map? ?? const {};
    // Read whether or not the Auth API is enabled, as the database API
    // verifies ID tokens with the signing keys, and admin keys, of this
    // section.
    var enabled = config['enabled'] == true;

    List<String> list(String name, String? variable) {
      var fromEnvironment = variable == null ? null : environment![variable];
      if (fromEnvironment != null) {
        return fromEnvironment
            .split(',')
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toList();
      }
      return [for (var value in config[name] as List? ?? const []) '$value'];
    }

    var signingKeys = [
      for (var path in list('signing_keys', 'PARIBASE_AUTH_SIGNING_KEYS'))
        OpenIdSigningKey.fromJwk(
          jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>,
        ),
    ];

    var methods = list('sign_in_methods', null).toSet();
    var unknown = methods.difference(signInMethods);
    if (unknown.isNotEmpty) {
      throw ArgumentError(
        'Unknown auth.sign_in_methods: ${unknown.join(', ')}',
      );
    }

    var hash = config['password_hash'] as Map? ?? const {};
    var rates = config['rate_limits'] as Map? ?? const {};
    const defaults = RateLimits();

    var issuer = config['issuer'] as String? ?? 'http://localhost:3000';
    return AuthConfig(
      enabled: enabled,
      projectId: config['project_id'] as String? ?? 'paribase',
      issuer: issuer,
      apiKeys: list('api_keys', null).toSet(),
      allowedOrigins: list('allowed_origins', null).toSet(),
      signingKeys: signingKeys,
      idTokenLifetime: Duration(
        seconds: config['id_token_lifetime_seconds'] as int? ?? 3600,
      ),
      enabledSignInMethods: config.containsKey('sign_in_methods')
          ? methods
          : const {'password', 'anonymous'},
      passwordMinLength: config['password_min_length'] as int? ?? 6,
      passwordSecurity: Argon2Security(
        'configured',
        m: hash['memory_kib'] as int? ?? defaultPasswordSecurity.m,
        t: hash['iterations'] as int? ?? defaultPasswordSecurity.t,
        p: hash['parallelism'] as int? ?? defaultPasswordSecurity.p,
      ),
      customTokenKeys: {
        for (var MapEntry(:key, :value)
            in (config['custom_token_keys'] as Map? ?? const {}).entries)
          '$key': _customTokenKey('$key', value as Map),
      },
      adminKeys: list('admin_keys', 'PARIBASE_AUTH_ADMIN_KEYS').toSet(),
      rateLimits: RateLimits(
        signInPerIpPerMinute:
            rates['sign_in_per_ip_per_minute'] as int? ??
            defaults.signInPerIpPerMinute,
        signUpPerIpPerHour:
            rates['sign_up_per_ip_per_hour'] as int? ??
            defaults.signUpPerIpPerHour,
        failedSignInsPerEmailPerHour:
            rates['failed_sign_ins_per_email_per_hour'] as int? ??
            defaults.failedSignInsPerEmailPerHour,
        sendOobCodePerEmailPerHour:
            rates['send_oob_code_per_email_per_hour'] as int? ??
            defaults.sendOobCodePerEmailPerHour,
        sendOobCodePerIpPerHour:
            rates['send_oob_code_per_ip_per_hour'] as int? ??
            defaults.sendOobCodePerIpPerHour,
        trustForwardedFor: rates['trust_x_forwarded_for'] == true,
        trustedProxies: _trustedProxies(rates['trusted_proxies']),
      ),
      requireHttps: config['require_https'] as bool? ?? production,
      email: EmailConfig.fromConfiguration(
        config,
        issuer: issuer,
        environment: environment,
      ),
      providers: providersOf(
        config['providers'] as Map?,
        environment: environment,
      ),
    );
  }

  static CustomTokenKey _customTokenKey(String iss, Map value) {
    if (value['hs256_secret'] case String secret) {
      if (utf8.encode(secret).length < 32) {
        throw ArgumentError(
          'auth.custom_token_keys.$iss.hs256_secret must be at least 32 bytes.',
        );
      }
      return CustomTokenKey.hs256(utf8.encode(secret));
    }
    if (value['rs256_public_jwk'] case String path) {
      var jwk = jsonDecode(File(path).readAsStringSync()) as Map;
      return CustomTokenKey.rs256({
        for (var MapEntry(:key, :value) in jwk.entries)
          // Of the public key alone.
          if (!const {'d', 'p', 'q', 'dp', 'dq', 'qi'}.contains(key))
            '$key': value,
      });
    }
    throw ArgumentError(
      'auth.custom_token_keys.$iss must have hs256_secret or rs256_public_jwk.',
    );
  }
}

int _trustedProxies(Object? value) {
  if (value == null) return const RateLimits().trustedProxies;
  if (value is int && value >= 1) return value;
  throw ArgumentError(
    'auth.rate_limits.trusted_proxies must be 1 or more, not $value.',
  );
}
