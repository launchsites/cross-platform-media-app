part of 'workspace_controller.dart';

extension EditingRecoveryWork on WorkspaceController {
  Future<void> _scanEditingRecovery() {
    final pending = _editingRecoveryWork;
    if (pending != null) return pending;
    if (busy ||
        _preparingFinishedMedia ||
        recording ||
        broadcastHealth.active ||
        exportPhase != null ||
        _shuttingDown) {
      return Future.value();
    }
    _editingRecoveryCancellation = MediaCancellation();
    late final Future<void> work;
    work = _performEditingRecovery().whenComplete(() {
      if (identical(_editingRecoveryWork, work)) _editingRecoveryWork = null;
      _nativeRecoveryId = null;
    });
    _editingRecoveryWork = work;
    return work;
  }

  Future<void> _performEditingRecovery() async {
    try {
      if (Platform.isIOS) {
        final id = const Uuid().v4();
        _nativeRecoveryId = id;
        await AppleRecordingEngine.recoverEditingExports(id);
      } else {
        final report = await MediaProcessor(
          ffmpegPath: ffmpegPath,
          ffprobePath: ffprobePath,
          recoveryDirectory: Directory(
            p.join(support.path, 'editing-recovery'),
          ),
        ).recoverInterruptedExports(cancellation: _editingRecoveryCancellation);
        if (report.issues.isNotEmpty) {
          notice =
              'Some unfinished exports need attention. Your original recordings were preserved.';
          _notifyOverlays();
        }
      }
    } on MediaCancelled {
      // Recording, streaming or app exit takes priority over idle maintenance.
    } catch (_) {
      if (_editingRecoveryCancellation?.isCancelled != true && !_shuttingDown) {
        notice =
            'Unfinished exports could not be checked. Your original recordings were preserved.';
        _notifyOverlays();
      }
    }
  }

  Future<void> _cancelEditingRecovery() async {
    _editingRecoveryCancellation?.cancel();
    final id = _nativeRecoveryId;
    if (id != null && Platform.isIOS) {
      await AppleRecordingEngine.cancelEditingExport(id);
    }
    await _editingRecoveryWork;
  }
}
