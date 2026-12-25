part of 'main.dart';

extension _GiftSettings on _WorkspaceShellState {
  Future<bool> _present(String path, String name) async {
    if (!mounted ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    return await const MethodChannel(
          'studio.gift/presentation',
        ).invokeMethod<bool>('open', {'path': path, 'firstName': name}) ??
        false;
  }

  void _schedulePresent() {
    if (!Platform.isIOS || !m.giftIdle || m.giftWorking || m.giftOpened) return;
    final gift = m.preparedGift;
    if (gift == null || _offeredGift == gift.file.sha256) return;
    final wait = gift.unlock.difference(DateTime.now());
    if (wait > Duration.zero) {
      if (_wakeAt == gift.unlock) return;
      _wakeAt = gift.unlock;
      _wake?.cancel();
      _wake = Timer(wait, () {
        _wakeAt = null;
        if (mounted) _refreshPresent();
      });
      return;
    }
    if (m.needsPresentCode(DateTime.now())) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          m.giftWorking ||
          m.giftOpened ||
          !m.giftIdle ||
          _offeredGift == gift.file.sha256 ||
          m.preparedGift?.file.sha256 != gift.file.sha256 ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      _offeredGift = gift.file.sha256;
      unawaited(run(() => m.showGift(preview: false, present: _present)));
    });
    WidgetsBinding.instance.scheduleFrame();
  }
}
