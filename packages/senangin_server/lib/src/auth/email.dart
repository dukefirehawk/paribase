import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:mailer/mailer.dart' as mailer;
import 'package:mailer/smtp_server.dart' as smtp;

/// An email of the Auth API: a link to reset a password, verify or change an
/// email, or sign in.
class Email {
  final String to;
  final String subject;
  final String text;
  final String html;

  const Email({
    required this.to,
    required this.subject,
    required this.text,
    required this.html,
  });
}

/// Sends the emails of the Auth API.
abstract class EmailSender {
  Future<void> send(Email email);
}

/// The sender of `auth.email`, as `Name <address>` or `address`.
class EmailAddress {
  final String address;
  final String? name;

  const EmailAddress(this.address, [this.name]);

  factory EmailAddress.parse(String text) {
    var match = RegExp(r'^\s*(.*?)\s*<([^<>\s]+@[^<>\s]+)>\s*$')
        .firstMatch(text);
    if (match != null) {
      var name = match[1]!.replaceAll('"', '').trim();
      return EmailAddress(match[2]!, name.isEmpty ? null : name);
    }
    if (RegExp(r'^[^\s@<>]+@[^\s@<>]+$').hasMatch(text.trim())) {
      return EmailAddress(text.trim());
    }
    throw ArgumentError('auth.email.from is not an email address: $text');
  }
}

/// The SMTP server of `auth.email.smtp`.
class SmtpSettings {
  final String host;
  final int port;

  /// Whether the connection is TLS from the start (port 465). Otherwise,
  /// STARTTLS is used when the server offers it.
  final bool ssl;

  /// Whether to send without TLS when the server does not offer STARTTLS,
  /// as a local test server does.
  final bool allowInsecure;
  final String? username;
  final String? password;

  const SmtpSettings({
    required this.host,
    this.port = 587,
    this.ssl = false,
    this.allowInsecure = false,
    this.username,
    this.password,
  });
}

/// Sends emails by SMTP.
class SmtpEmailSender implements EmailSender {
  final SmtpSettings settings;
  final EmailAddress from;

  SmtpEmailSender(this.settings, this.from);

  @override
  Future<void> send(Email email) async {
    var server = smtp.SmtpServer(
      settings.host,
      port: settings.port,
      ssl: settings.ssl,
      allowInsecure: settings.allowInsecure,
      username: settings.username,
      password: settings.password,
    );
    var message = mailer.Message()
      ..from = mailer.Address(from.address, from.name)
      ..recipients.add(email.to)
      ..subject = email.subject
      ..text = email.text
      ..html = email.html;
    await mailer.send(message, server, timeout: const Duration(seconds: 30));
  }
}

/// Writes emails to the log instead of sending them, for development: the
/// links in them work as sent ones would.
class LogEmailSender implements EmailSender {
  final Logger logger;

  LogEmailSender([Logger? logger])
    : logger = logger ?? Logger('senangin.email');

  @override
  Future<void> send(Email email) async {
    logger.info(
      'Email to ${email.to} (auth.email.transport is "log", so it is not '
      'sent): ${email.subject}\n${email.text}',
    );
  }
}

/// The settings of `auth.email` (see `docs/auth-spec.md`, 5.8 and 6).
class EmailConfig {
  /// The page that links lead to, which completes the action.
  final String actionUrl;
  final EmailAddress from;

  /// How long a code is valid.
  final Duration codeLifetime;
  final EmailSender sender;

  const EmailConfig({
    required this.actionUrl,
    required this.from,
    this.codeLifetime = const Duration(hours: 1),
    required this.sender,
  });

  /// The `email` section of [auth], or `null` if it has no `transport`, when
  /// the endpoints that send emails answer `OPERATION_NOT_ALLOWED`. The
  /// `SENANGIN_AUTH_SMTP_PASSWORD` environment variable overrides its SMTP
  /// password.
  static EmailConfig? fromConfiguration(
    Map auth, {
    required String issuer,
    Map<String, String>? environment,
  }) {
    environment ??= Platform.environment;
    var config = auth['email'] as Map?;
    var transport = config?['transport'];
    if (config == null || transport == null) return null;

    var from = EmailAddress.parse(
      config['from'] as String? ?? 'no-reply@localhost',
    );
    EmailSender sender;
    switch (transport) {
      case 'smtp':
        var settings = config['smtp'] as Map? ?? const {};
        var host = settings['host'];
        if (host is! String || host.isEmpty) {
          throw ArgumentError('auth.email.smtp.host is required.');
        }
        sender = SmtpEmailSender(
          SmtpSettings(
            host: host,
            port: settings['port'] as int? ?? 587,
            ssl: settings['ssl'] == true,
            allowInsecure: settings['allow_insecure'] == true,
            username: settings['username'] as String?,
            password:
                environment['SENANGIN_AUTH_SMTP_PASSWORD'] ??
                settings['password'] as String?,
          ),
          from,
        );
      case 'log':
        sender = LogEmailSender();
      default:
        throw ArgumentError(
          'auth.email.transport must be smtp or log, not $transport.',
        );
    }
    return EmailConfig(
      actionUrl: config['action_url'] as String? ?? '$issuer/auth/action',
      from: from,
      codeLifetime: Duration(
        minutes: config['code_lifetime_minutes'] as int? ?? 60,
      ),
      sender: sender,
    );
  }
}
