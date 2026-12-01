import 'dart:math';

const _alphabet =
    '-0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz';

/// Generates the keys of `POST` requests, as the Firebase Realtime Database
/// does: 20 characters, of which the first 8 encode the time in milliseconds
/// and the last 12 are random, so keys sort by the time they were made.
///
/// Keys made in the same millisecond increment the random part of the one
/// before, so they sort in the order they were made too.
class PushIdGenerator {
  final Random _random;
  final int Function() _now;

  int _lastTime = -1;
  final _lastRandom = List<int>.filled(12, 0);

  PushIdGenerator({Random? random, int Function()? now})
    : _random = random ?? Random.secure(),
      _now = now ?? (() => DateTime.now().millisecondsSinceEpoch);

  String next() {
    var time = _now();
    var duplicate = time == _lastTime;
    _lastTime = time;

    var timeChars = List<String>.filled(8, '');
    for (var i = 7; i >= 0; i--) {
      timeChars[i] = _alphabet[time % 64];
      time ~/= 64;
    }

    if (!duplicate) {
      for (var i = 0; i < 12; i++) {
        _lastRandom[i] = _random.nextInt(64);
      }
    } else {
      // Increment the random part, carrying over from the end.
      var i = 11;
      while (i >= 0 && _lastRandom[i] == 63) {
        _lastRandom[i] = 0;
        i--;
      }
      if (i >= 0) _lastRandom[i]++;
    }

    return timeChars.join() + _lastRandom.map((c) => _alphabet[c]).join();
  }
}
