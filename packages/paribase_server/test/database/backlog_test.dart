import 'package:paribase_server/src/database/backlog.dart';
import 'package:test/test.dart';

void main() {
  const wait = Duration(milliseconds: 300);
  late int stalls;
  late Backlog backlog;

  setUp(() {
    stalls = 0;
    backlog = Backlog(
      maxBytes: 10,
      stallTimeout: const Duration(milliseconds: 150),
      onStalled: () => stalls++,
    );
  });

  tearDown(() => backlog.end());

  test('a client that takes nothing is cut off', () async {
    backlog.add(20);
    await Future<void>.delayed(wait);
    expect(stalls, 1);
  });

  test('one that takes something has as long again', () async {
    backlog.add(20);
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      backlog.progress();
    }
    expect(stalls, 0);
  });

  test('one that is sent something large has longer', () async {
    // A second at the slowest.
    backlog.sending = 128 * 1024;
    backlog.add(20);
    await Future<void>.delayed(wait);
    expect(stalls, 0);
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(stalls, 1);
  });

  test('what waits is bounded', () {
    backlog.add(321);
    expect(stalls, 1);
  });
}
