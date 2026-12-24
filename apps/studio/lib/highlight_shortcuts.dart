import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// The Windows host registers only these four chords. No general keyboard
/// events or recording identifiers go over the channel.
class HighlightShortcuts extends ChangeNotifier {
  HighlightShortcuts({required this.liveId, required this.save}) {
    _channel.setMethodCallHandler(_receive);
    sync();
  }

  static const _channel = MethodChannel('media_workspace/highlights');
  static const _seconds = [30, 60, 180, 300];
  static const _names = ['30s', '1 min', '3 min', '5 min'];
  final String? Function() liveId;
  final Future<void> Function(Duration) save;
  int _epoch = 0;
  String? _recording;
  int? _mask;
  String? _feedback;
  Timer? _timer;
  bool _closed = false;

  String? get hint {
    if (_recording == null || _mask == null) return null;
    if (_feedback != null) return _feedback;
    final keys = [
      for (var i = 0; i < _seconds.length; i++)
        if (_mask! & (1 << i) != 0) 'F${5 + i} · ${_names[i]}',
    ];
    if (keys.isEmpty) return 'Shortcuts unavailable. Use Highlight above.';
    return 'In game, hold Ctrl + Shift and press  ${keys.join('     ')}';
  }

  void sync() {
    if (_closed) return;
    final next = liveId();
    if (_epoch != 0 && _recording == next) return;
    _timer?.cancel();
    _feedback = null;
    _mask = null;
    _recording = next;
    final epoch = ++_epoch;
    unawaited(_configure(epoch, next != null));
    notifyListeners();
  }

  Future<void> _configure(int epoch, bool enable) async {
    var mask = 0;
    try {
      mask =
          await _channel.invokeMethod<int>('configure', enable ? epoch : 0) ??
          0;
    } catch (_) {
      // The on-screen Highlight control remains usable on older hosts.
    }
    if (_closed || _epoch != epoch || !enable) return;
    _mask = mask;
    notifyListeners();
  }

  Future<void> _receive(MethodCall call) async {
    final args = call.arguments;
    if (call.method != 'mark' ||
        _closed ||
        _recording == null ||
        liveId() != _recording ||
        args is! List ||
        args.length != 2 ||
        args[0] != _epoch ||
        args[1] is! int) {
      return;
    }
    final key = args[1] as int;
    if (key < 0 || key >= _seconds.length || ((_mask ?? 0) & (1 << key)) == 0) {
      return;
    }
    final epoch = _epoch;
    String message;
    try {
      await save(Duration(seconds: _seconds[key]));
      message = 'Highlight saved to Gallery → Clips';
    } catch (_) {
      message = 'Couldn’t mark that moment. Try Highlight again.';
    }
    if (_closed || epoch != _epoch || liveId() != _recording) return;
    _feedback = message;
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 3), () {
      _feedback = null;
      notifyListeners();
    });
    notifyListeners();
  }

  @override
  void dispose() {
    _closed = true;
    _timer?.cancel();
    _channel.setMethodCallHandler(null);
    unawaited(_configure(++_epoch, false));
    super.dispose();
  }
}

class HighlightHint extends StatelessWidget {
  const HighlightHint(this.shortcuts, {super.key});
  final HighlightShortcuts shortcuts;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: shortcuts,
    builder: (context, _) {
      final text = shortcuts.hint;
      if (text == null) return const SizedBox.shrink();
      return Semantics(
        liveRegion: true,
        child: Text(
          text,
          style: Theme.of(context).textTheme.bodySmall,
          textAlign: TextAlign.center,
        ),
      );
    },
  );
}
