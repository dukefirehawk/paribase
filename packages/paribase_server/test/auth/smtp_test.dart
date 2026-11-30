import 'dart:convert';
import 'dart:io';

import 'package:paribase_server/src/auth/email.dart';
import 'package:test/test.dart';

/// Sends an email through a local SMTP server that keeps what it receives:
/// [Mailpit](https://mailpit.axllent.org), on `MAILPIT_HOST` (default
/// `localhost`), SMTP port 1025 and API port 8025. Start one with
///
///     podman run --rm -p 1025:1025 -p 8025:8025 docker.io/axllent/mailpit:v1.27
///
/// Skipped if it is not reachable.
void main() async {
  var host = Platform.environment['MAILPIT_HOST'] ?? 'localhost';
  var http = HttpClient();
  Future<Object?> api(String method, String path) async {
    var request = await http.openUrl(
      method,
      Uri.parse('http://$host:8025$path'),
    );
    var response = await request.close();
    var body = await response.transform(utf8.decoder).join();
    try {
      return jsonDecode(body);
    } on FormatException {
      // As `ok` of a DELETE.
      return body;
    }
  }

  var reachable = true;
  try {
    await api('GET', '/api/v1/messages').timeout(const Duration(seconds: 2));
  } catch (_) {
    reachable = false;
  }

  tearDownAll(() => http.close(force: true));

  test('emails are sent by SMTP', () async {
    await api('DELETE', '/api/v1/messages');
    var sender = SmtpEmailSender(
      SmtpSettings(host: host, port: 1025, allowInsecure: true),
      EmailAddress.parse('Demo <no-reply@example.com>'),
    );
    await sender.send(
      const Email(
        to: 'alice@example.com',
        subject: 'Reset your password for demo',
        text: 'Follow this link: https://auth.example.com/auth/action?x=1',
        html: '<p><a href="https://auth.example.com/auth/action?x=1">Reset</a></p>',
      ),
    );

    var messages =
        (await api('GET', '/api/v1/messages') as Map)['messages'] as List;
    var message = messages.single as Map;
    expect(message['Subject'], 'Reset your password for demo');
    expect((message['From'] as Map)['Address'], 'no-reply@example.com');
    expect((message['From'] as Map)['Name'], 'Demo');
    expect(
      ((message['To'] as List).single as Map)['Address'],
      'alice@example.com',
    );
    var full = await api('GET', '/api/v1/message/${message['ID']}') as Map;
    expect(full['Text'], contains('https://auth.example.com/auth/action?x=1'));
    expect(
      full['HTML'],
      contains('<a href="https://auth.example.com/auth/action?x=1">'),
    );
  }, skip: reachable ? false : 'Mailpit is not reachable');

  test('the sender of auth.email is parsed', () {
    var named = EmailAddress.parse('"Demo App" <no-reply@example.com>');
    expect(named.address, 'no-reply@example.com');
    expect(named.name, 'Demo App');
    expect(EmailAddress.parse('a@example.com').name, isNull);
    expect(() => EmailAddress.parse('nope'), throwsArgumentError);
  });

  test('auth.email is read from the configuration', () {
    expect(EmailConfig.fromConfiguration({}, issuer: 'https://a'), isNull);
    var config = EmailConfig.fromConfiguration(
      {
        'email': {
          'transport': 'smtp',
          'from': 'no-reply@example.com',
          'smtp': {'host': 'smtp.example.com', 'port': 465, 'ssl': true},
        },
      },
      issuer: 'https://auth.example.com',
      environment: {'PARIBASE_AUTH_SMTP_PASSWORD': 'secret'},
    )!;
    expect(config.actionUrl, 'https://auth.example.com/auth/action');
    var smtp = (config.sender as SmtpEmailSender).settings;
    expect(smtp.host, 'smtp.example.com');
    expect(smtp.port, 465);
    expect(smtp.ssl, isTrue);
    expect(smtp.password, 'secret');
    expect(
      EmailConfig.fromConfiguration({
        'email': {'transport': 'log'},
      }, issuer: 'https://a')!.sender,
      isA<LogEmailSender>(),
    );
    expect(
      () => EmailConfig.fromConfiguration({
        'email': {'transport': 'pigeon'},
      }, issuer: 'https://a'),
      throwsArgumentError,
    );
  });
}
