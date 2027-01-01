import 'dart:async';

/// What waits to be sent to a client, and whether the client still reads.
///
/// A large write makes many events at once, which wait for each other even
/// when the client reads as fast as it can. So a client is not cut off for
/// what waits alone, but when more than [maxBytes] waits and nothing was sent
/// for [stallTimeout]; or at once when [_maxBursts] times as much waits, so
/// that the memory it takes is bounded.
class Backlog {
  final int maxBytes;
  final Duration stallTimeout;

  /// Called once, when the client is to be cut off.
  final void Function() onStalled;

  static const _maxBursts = 32;

  /// The size of what is being sent, if [progress] is only told of once it is
  /// all sent: it has longer, by [_slowest].
  var sending = 0;

  /// The slowest that a client may take it, in bytes a second.
  static const _slowest = 128 * 1024;

  Duration get _timeout =>
      stallTimeout + Duration(milliseconds: sending * 1000 ~/ _slowest);

  var _waiting = 0;
  var _ended = false;
  Timer? _timer;

  Backlog({
    required this.maxBytes,
    required this.stallTimeout,
    required this.onStalled,
  });

  /// Something of [size] waits.
  void add(int size) {
    if (_ended) return;
    _waiting += size;
    if (_waiting > maxBytes * _maxBursts) {
      _stalled();
    } else if (_waiting > maxBytes) {
      _timer ??= Timer(_timeout, _stalled);
    }
  }

  /// Something of [size] waits no more.
  void remove(int size) => _waiting -= size;

  /// The client took something: it has [stallTimeout] again for the next.
  void progress() {
    _timer?.cancel();
    _timer = _ended || _waiting <= maxBytes ? null : Timer(_timeout, _stalled);
  }

  /// Stops watching, as the stream ends.
  void end() {
    _ended = true;
    _timer?.cancel();
  }

  void _stalled() {
    if (_ended) return;
    end();
    onStalled();
  }
}
