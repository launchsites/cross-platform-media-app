part of 'main.dart';

extension _GiftSettings on _WorkspaceShellState {
  Future<void> _sendPresent() async {
    final account = m.connections?.telegram;
    final workspace = m.workspace;
    if (account == null || !account.ready || workspace == null) return;
    final tag = await chooseGiftRecipient(context, account);
    if (tag == null || !mounted) return;
    final file = await openFile();
    if (file == null || !mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Post Christmas video?'),
        content: Text(
          'Everyone in the Telegram channel for ${workspace.name} can watch ${file.name}. Only the chosen account gets the present in Studio.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Post to channel'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    if (!identical(m.connections?.telegram, account) ||
        !identical(m.workspace, workspace)) {
      throw StateError(
        'The Telegram account or channel changed. Choose again.',
      );
    }
    await m.shareGift(file.path, tag);
  }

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

  List<Widget> _giftControls() {
    if (m.workspace?.storageProviderId != 'telegram' ||
        m.connections?.telegram?.ready != true) {
      return [];
    }
    final ready = m.preparedGift;
    final available = m.availableGift;
    final enabled = m.giftIdle && !m.giftWorking;
    return [
      if (Platform.isIOS &&
          available != null &&
          available.file.sha256 != ready?.file.sha256)
        ListTile(
          leading: const Icon(Icons.card_giftcard_rounded),
          title: Text(
            m.giftWorking ? 'Preparing present…' : 'Prepare Christmas present',
          ),
          subtitle: Text(
            'Download ${_bytes(available.file.bytes)} for 6 am on 25 December ${available.tag.year}.',
          ),
          onTap: enabled ? () => run(() => m.prepareGift(available)) : null,
        ),
      if (Platform.isIOS && ready != null)
        ListTile(
          leading: const Icon(Icons.card_giftcard_rounded),
          title: Text(
            m.giftOpened
                ? 'Relive Christmas morning'
                : 'Preview Christmas morning',
          ),
          subtitle: Text(
            m.giftOpened
                ? 'Watch your present again.'
                : 'Ready for 6 am on 25 December ${ready.tag.year}. Previewing keeps it wrapped.',
          ),
          onTap: enabled
              ? () => run(() => m.showGift(preview: true, present: _present))
              : null,
        ),
      if (_showsDecemberAccents)
        ListTile(
          leading: const Icon(Icons.redeem_rounded),
          title: const Text('Send a Christmas video'),
          subtitle: const Text(
            'Choose who gets the present in your shared channel.',
          ),
          onTap: enabled ? () => run(_sendPresent) : null,
        ),
    ];
  }
}
