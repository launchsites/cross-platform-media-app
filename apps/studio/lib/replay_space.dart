part of 'workspace_controller.dart';

extension ReplayStorage on WorkspaceController {
  Future<int?> _replayFree() async {
    if (Platform.isWindows) {
      return (await WindowsRecordingDiskProbe().capacity(
        support,
      )).availableBytes;
    }
    final result = await AppleRecordingEngine.channel
        .invokeMapMethod<String, dynamic>('state');
    return (result?['availableBytes'] as num?)?.toInt();
  }

  Future<void> makeReplayRoom({
    required int bytes,
    required void Function(String) status,
    required bool Function() active,
    required Future<bool> Function(int, int) approveOriginals,
  }) async {
    if ((!Platform.isIOS && !Platform.isWindows) || bytes <= 0) return;
    final selected = workspace;
    final account = connections?.telegram;
    bool current() =>
        active() &&
        !_shuttingDown &&
        workspace?.id == selected?.id &&
        workspace?.storageDestinationId == selected?.storageDestinationId &&
        identical(account, connections?.telegram);
    bool eligible() =>
        current() &&
        selected?.storageProviderId == 'telegram' &&
        account?.ready == true &&
        canCleanMedia &&
        !indexing &&
        storageIdle;
    // One small working margin, independent of the capture-card reserve.
    final goal = bytes + 256000000;
    Future<bool> enough() async {
      if (!current()) return true;
      final free = await _replayFree();
      return !current() || free == null || free >= goal;
    }

    final short = await reclaimForReplay(
      requiredBytes: goal,
      capacity: _replayFree,
      active: current,
      stages: [
        (deficit) async {
          if (!eligible() || account == null) return;
          status('Making room in the Telegram cache…');
          try {
            final stats = await account.request('getStorageStatistics', {
              'chat_limit': 0,
            });
            var available = 0;
            for (final chat
                in (stats['by_chat'] as List? ?? const []).whereType<Map>()) {
              for (final item
                  in (chat['by_file_type'] as List? ?? const [])
                      .whereType<Map>()) {
                final type = item['file_type'];
                if (type is Map &&
                    const {
                      'fileTypeVideo',
                      'fileTypeDocument',
                    }.contains(type['@type'])) {
                  available += int.tryParse('${item['size']}') ?? 0;
                }
              }
            }
            if (available > 0 && eligible()) {
              await clearTelegramMedia(
                retainBytes: math.max(0, available - deficit),
              );
            }
          } on Exception {
            // Failure to inspect TDLib's temporary cache never authorises deletion.
          }
        },
        (_) async {
          if (!eligible()) return;
          status('Checking older downloads in Telegram…');
          await clearRecordingCache(
            manual: false,
            enough: enough,
            active: current,
          );
        },
        if (Platform.isIOS || Platform.isWindows)
          (deficit) async {
            if (!eligible()) return;
            status('Checking backed-up recordings…');
            await clearBackedUpCaptures(
              stopWhen: enough,
              needed: deficit,
              active: current,
              confirm: (count, size) async =>
                  current() && await approveOriginals(count, size),
            );
          },
      ],
    );
    if (!current()) {
      throw const ImportFailure(
        'Import stopped. Open the same gallery to continue.',
      );
    }
    if (short > 0) {
      final amount = (short / 100000000).ceil() / 10;
      throw ImportFailure(
        'Another ${amount.toStringAsFixed(1)} GB needed. ${!storageIdle
            ? "Finish active transfers or recording and retry."
            : account?.ready != true
            ? "Reconnect Telegram to check saved copies."
            : "Free space on this device and retry."} Unsent footage is safe.',
      );
    }
  }
}

extension SharedReplayCache on WorkspaceController {
  Future<int> _releaseSharedDownloads(
    List<RemoteFile> live,
    String workspaceId,
    bool Function() current,
    Future<bool> Function() enough,
  ) async {
    final root = Directory(p.join(support.path, 'shared-files'));
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(workspaceId) ||
        !current()) {
      return 0;
    }
    final index = {for (final file in live) file.key: file};
    final history = jobs.toList()
      ..sort((a, b) => a.updatedUtc.compareTo(b.updatedUtc));
    var freed = 0;
    for (final job in history) {
      final remote = index[job.remoteKey];
      if (remote == null ||
          !replaceableSharedDownload(job, remote, workspaceId)) {
        continue;
      }
      if (!current() || await enough()) break;
      final keyHash = sha256.convert(utf8.encode(remote.key)).toString();
      final folder = p.join(root.path, workspaceId, keyHash);
      final path = p.join(folder, _sharedFilename(remote.key));
      if (resolveLocalMediaPath(job.localPath) != path) continue;
      bool unused() =>
          current() &&
          !jobs.any(
            (j) =>
                resolveLocalMediaPath(j.localPath) == path &&
                (j.direction != TransferDirection.download ||
                    j.status != TransferStatus.completed),
          );
      bool owned() {
        if (!unused()) return false;
        for (final dir in [root.path, p.dirname(folder), folder]) {
          if (FileSystemEntity.typeSync(dir, followLinks: false) !=
              FileSystemEntityType.directory) {
            return false;
          }
        }
        return FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.file;
      }

      try {
        if (!owned()) continue;
        final file = File(path);
        final before = await file.stat();
        if (before.size != remote.bytes ||
            await cleanupDigest(file) != remote.sha256) {
          continue;
        }
        if (!unused() || await enough()) break;
        final state = await connections!.telegram!.request('getCurrentState');
        if (!StudioStoragePolicy.telegramReady(state) || !owned()) break;
        final after = file.statSync();
        if (after.type != FileSystemEntityType.file ||
            after.size != before.size ||
            after.changed != before.changed ||
            after.modified != before.modified) {
          continue;
        }
        await file.delete();
        freed += before.size;
      } on FileSystemException {
        continue;
      }
    }
    if (freed > 0 && !_shuttingDown) {
      StudioStorage._usageRevision[this] = storageRevision + 1;
      notifyListeners();
    }
    return freed;
  }
}
