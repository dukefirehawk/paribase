import 'dart:convert';

/// An account of an identity provider linked to a user (see
/// `docs/auth-spec.md`, 5.13).
class ProviderIdentity {
  final String providerId;

  /// The provider's id of the user.
  final String rawId;
  final String? email;
  final String? displayName;
  final String? photoUrl;

  const ProviderIdentity({
    required this.providerId,
    required this.rawId,
    this.email,
    this.displayName,
    this.photoUrl,
  });

  Map<String, Object?> toDocument() => {
    'providerId': providerId,
    'rawId': rawId,
    'email': ?email,
    'displayName': ?displayName,
    'photoUrl': ?photoUrl,
  };

  factory ProviderIdentity.fromDocument(Map document) => ProviderIdentity(
    providerId: document['providerId'] as String,
    rawId: document['rawId'] as String,
    email: document['email'] as String?,
    displayName: document['displayName'] as String?,
    photoUrl: document['photoUrl'] as String?,
  );
}

/// An account (see `docs/auth-spec.md`, 2).
class AuthUser {
  final String uid;

  /// The email, in its stored form (see [normalizeEmail]).
  final String? email;
  final String? passwordHash;
  final String? displayName;
  final String? photoUrl;
  final bool emailVerified;
  final bool disabled;
  final Map<String, Object?> customClaims;

  /// `password`, `anonymous`, `custom`, or the id of the identity provider
  /// the user was made by.
  final String provider;

  /// The accounts of identity providers linked to the user.
  final List<ProviderIdentity> identities;

  /// Tokens issued before, in seconds since the epoch, are revoked.
  final int validSince;

  /// How many times the user's tokens were revoked. Tokens and codes carry the
  /// number of when they were issued, and are revoked once it is higher here:
  /// [validSince] alone, in seconds, would leave those of the same second.
  final int revocations;

  /// In milliseconds since the epoch.
  final int createdAt;
  final int? lastLoginAt;
  final int? lastRefreshAt;
  final int? passwordUpdatedAt;

  const AuthUser({
    required this.uid,
    this.email,
    this.passwordHash,
    this.displayName,
    this.photoUrl,
    this.emailVerified = false,
    this.disabled = false,
    this.customClaims = const {},
    required this.provider,
    this.identities = const [],
    required this.validSince,
    this.revocations = 0,
    required this.createdAt,
    this.lastLoginAt,
    this.lastRefreshAt,
    this.passwordUpdatedAt,
  });

  static const _unset = Object();

  /// A copy with other values. Giving [validSince] counts as one of the
  /// [revocations], which revokes every token there is, unless [revokesAll] is
  /// false: then only those issued before [validSince] are revoked.
  AuthUser copyWith({
    Object? email = _unset,
    Object? passwordHash = _unset,
    Object? displayName = _unset,
    Object? photoUrl = _unset,
    bool? emailVerified,
    bool? disabled,
    Map<String, Object?>? customClaims,
    String? provider,
    List<ProviderIdentity>? identities,
    int? validSince,
    bool revokesAll = true,
    int? lastLoginAt,
    int? lastRefreshAt,
    int? passwordUpdatedAt,
  }) => AuthUser(
    uid: uid,
    email: identical(email, _unset) ? this.email : email as String?,
    passwordHash: identical(passwordHash, _unset)
        ? this.passwordHash
        : passwordHash as String?,
    displayName: identical(displayName, _unset)
        ? this.displayName
        : displayName as String?,
    photoUrl: identical(photoUrl, _unset) ? this.photoUrl : photoUrl as String?,
    emailVerified: emailVerified ?? this.emailVerified,
    disabled: disabled ?? this.disabled,
    customClaims: customClaims ?? this.customClaims,
    provider: provider ?? this.provider,
    identities: identities ?? this.identities,
    validSince: validSince ?? this.validSince,
    revocations: validSince == null || !revokesAll
        ? revocations
        : revocations + 1,
    createdAt: createdAt,
    lastLoginAt: lastLoginAt ?? this.lastLoginAt,
    lastRefreshAt: lastRefreshAt ?? this.lastRefreshAt,
    passwordUpdatedAt: passwordUpdatedAt ?? this.passwordUpdatedAt,
  );

  /// The document of `_auth_users`.
  Map<String, Object?> toDocument() => {
    'id': uid,
    'email': ?email,
    'passwordHash': ?passwordHash,
    'displayName': ?displayName,
    'photoUrl': ?photoUrl,
    'emailVerified': emailVerified,
    'disabled': disabled,
    'customClaims': customClaims,
    'provider': provider,
    'identities': [for (var identity in identities) identity.toDocument()],
    'validSince': validSince,
    'revocations': revocations,
    'createdAt': createdAt,
    'lastLoginAt': ?lastLoginAt,
    'lastRefreshAt': ?lastRefreshAt,
    'passwordUpdatedAt': ?passwordUpdatedAt,
  };

  factory AuthUser.fromDocument(Map document) => AuthUser(
    uid: document['id'] as String,
    email: document['email'] as String?,
    passwordHash: document['passwordHash'] as String?,
    displayName: document['displayName'] as String?,
    photoUrl: document['photoUrl'] as String?,
    emailVerified: document['emailVerified'] as bool? ?? false,
    disabled: document['disabled'] as bool? ?? false,
    customClaims: Map<String, Object?>.from(
      document['customClaims'] as Map? ?? const {},
    ),
    provider: document['provider'] as String,
    identities: [
      for (var identity in document['identities'] as List? ?? const [])
        ProviderIdentity.fromDocument(identity as Map),
    ],
    validSince: (document['validSince'] as num).toInt(),
    revocations: (document['revocations'] as num?)?.toInt() ?? 0,
    createdAt: (document['createdAt'] as num).toInt(),
    lastLoginAt: (document['lastLoginAt'] as num?)?.toInt(),
    lastRefreshAt: (document['lastRefreshAt'] as num?)?.toInt(),
    passwordUpdatedAt: (document['passwordUpdatedAt'] as num?)?.toInt(),
  );

  /// The claims of the user in its ID tokens: its email, profile and custom
  /// claims (see `docs/auth-spec.md`, 3.1).
  Map<String, Object?> get tokenClaims => {
    ...customClaims,
    if (email != null) ...{'email': email, 'email_verified': emailVerified},
    'name': ?displayName,
    'picture': ?photoUrl,
  };

  /// The `firebase.identities` of its ID tokens.
  Map<String, Object?> get tokenIdentities => {
    for (var identity in identities) identity.providerId: [identity.rawId],
    if (email != null) 'email': [email],
  };

  /// The identity of [providerId], if it is linked.
  ProviderIdentity? identityOf(String providerId) {
    for (var identity in identities) {
      if (identity.providerId == providerId) return identity;
    }
    return null;
  }

  /// The user as `accounts:lookup` returns it (see `docs/auth-spec.md`, 5.4).
  Map<String, Object?> toLookupJson() => {
    'localId': uid,
    'email': ?email,
    'emailVerified': emailVerified,
    'displayName': ?displayName,
    'photoUrl': ?photoUrl,
    'providerUserInfo': [
      if (email != null && provider == 'password')
        {
          'providerId': 'password',
          'email': email,
          'federatedId': email,
          'rawId': email,
          'displayName': ?displayName,
          'photoUrl': ?photoUrl,
        },
      for (var identity in identities)
        {
          'providerId': identity.providerId,
          'federatedId': identity.rawId,
          'rawId': identity.rawId,
          'email': ?identity.email,
          'displayName': ?identity.displayName,
          'photoUrl': ?identity.photoUrl,
        },
    ],
    'passwordUpdatedAt': ?passwordUpdatedAt,
    'validSince': '$validSince',
    'disabled': disabled,
    'lastLoginAt': ?lastLoginAt?.toString(),
    'createdAt': '$createdAt',
    if (lastRefreshAt != null)
      'lastRefreshAt': DateTime.fromMillisecondsSinceEpoch(
        lastRefreshAt!,
        isUtc: true,
      ).toIso8601String(),
    if (customClaims.isNotEmpty) 'customAttributes': jsonEncode(customClaims),
  };
}

final _email = RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$');

/// The stored form of [email]: trimmed and lower-cased, or `null` if it is
/// not an email address.
String? normalizeEmail(String email) {
  var normalized = email.trim().toLowerCase();
  if (normalized.length > 254 || !_email.hasMatch(normalized)) return null;
  return normalized;
}
