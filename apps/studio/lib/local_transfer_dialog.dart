part of 'main.dart';

class _TransferDialog extends StatefulWidget {
  const _TransferDialog({
    required this.folder,
    required this.read,
    required this.write,
  });
  final String folder;
  final Object? Function(String) read;
  final void Function(String, Object?) write;
  @override
  State<_TransferDialog> createState() => _TransferDialogState();
}

class _TransferDialogState extends State<_TransferDialog> {
  final devices = <String, SendDevice>{};
  final pin = TextEditingController();
  StreamSubscription<SendDevice>? scanner;
  SendDevice? selected;
  SendBatch? batch;
  bool working = false, needsPin = false, stopping = false;
  String? issue;
  String checking = 'Checking your files…';
  int last = 0;

  @override
  void initState() {
    super.initState();
    _discover();
    unawaited(_open());
  }

  void _discover() {
    unawaited(scanner?.cancel());
    devices.clear();
    issue = null;
    scanner = SendDevice.discover().listen(
      (peer) {
        if (mounted && selected == null && devices.length < 24) {
          setState(() => devices[peer.fingerprint] = peer);
        }
      },
      onError: (Object e) {
        if (mounted && selected == null) {
          setState(
            () => issue =
                'Can’t find devices. Close LocalSend on this PC and try again, or use the desktop app.',
          );
        }
      },
    );
  }

  Future<void> _open() async {
    try {
      final result = await SendBatch.open(
        widget.folder,
        stopped: () => !mounted,
        progress: (n, total) {
          if (mounted) setState(() => checking = 'Checking file $n of $total…');
        },
      );
      if (mounted) setState(() => batch = result);
    } catch (_) {
      if (mounted) {
        setState(
          () => checking =
              'Choose a finished Studio export folder with all its files.',
        );
      }
    }
  }

  @override
  void dispose() {
    unawaited(scanner?.cancel());
    unawaited(batch?.stop());
    pin.dispose();
    super.dispose();
  }

  void _select(SendDevice peer) {
    unawaited(scanner?.cancel());
    scanner = null;
    final b = batch!;
    b.restore(widget.read(b.receiptKey(peer.fingerprint)));
    setState(() {
      selected = peer;
      issue = null;
      needsPin = false;
      pin.clear();
    });
  }

  void _save(Map<String, String> value) =>
      widget.write(batch!.receiptKey(selected!.fingerprint), value);
  Future<void> _send() async {
    if (working) return;
    final b = batch!, peer = selected!;
    setState(() {
      working = true;
      issue = null;
      stopping = false;
    });
    try {
      LanIdentity identity;
      try {
        identity = await LanIdentity.create();
      } catch (_) {
        throw const SendIssue(
          'Can’t start a secure transfer. Choose Change device, then use LocalSend on this PC.',
        );
      }
      if (stopping || !mounted) return;
      await b.send(
        LocalSendClient(peer.address, peer.port, peer.fingerprint, identity),
        pin: needsPin ? pin.text.trim() : null,
        changed: () {
          final now = DateTime.now().millisecondsSinceEpoch;
          if (mounted && now - last >= 150) {
            last = now;
            setState(() {});
          }
        },
        persist: _save,
      );
    } on SendIssue catch (e) {
      issue = e.message;
      needsPin = e.code == 401;
    } catch (_) {
      issue =
          'Connection interrupted. Reopen LocalSend on the same device. Check any unconfirmed files before retrying.';
    } finally {
      if (mounted) {
        setState(() {
          working = false;
          if (stopping) issue = 'Stopped. Confirmed files stay saved.';
          stopping = false;
          pin.clear();
        });
      }
    }
  }

  Future<void> _resolve(SendItem f) async {
    final received = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Did this file arrive?'),
        content: Text(
          'Look for “${f.name}” on the other device. Sending it again could create a duplicate.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Check later'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('No, queue it again'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Yes, it arrived'),
          ),
        ],
      ),
    );
    if (!mounted || received == null) return;
    setState(() {
      f.state = received ? SendState.received : SendState.waiting;
      f.sent = received ? f.bytes : 0;
      _save(batch!.receipts);
    });
  }

  String _label(SendItem f) => switch (f.state) {
    SendState.waiting => 'Ready',
    SendState.sending =>
      f.sent == f.bytes
          ? 'Waiting for confirmation'
          : '${(100 * f.sent / f.bytes).toStringAsFixed(1)}%',
    SendState.received => 'Received',
    SendState.skipped => 'Skipped on device',
    SendState.failed => 'Failed',
    SendState.unconfirmed => 'Check on device',
    SendState.changed => 'File changed',
  };

  @override
  Widget build(BuildContext context) {
    final peer = selected, b = batch;
    final ready =
        b != null &&
        b.items.any(
          (f) => f.state == SendState.waiting || f.state == SendState.failed,
        );
    final done =
        b?.items.where((f) => f.state == SendState.received).length ?? 0;
    return PopScope(
      canPop: !working,
      child: AlertDialog(
        title: Text(
          peer == null
              ? 'Send over Wi-Fi'
              : b!.complete
              ? 'Files received'
              : peer.alias,
        ),
        content: SizedBox(
          width: 470,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (issue != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: Text(
                      issue!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                if (peer == null) ...[
                  const Text('1. Connect both devices to the same Wi-Fi.'),
                  const SizedBox(height: 10),
                  const Text(
                    '2. Install LocalSend on the receiving device. Open it now and allow local network access.',
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () =>
                          launchUrl(Uri.https('localsend.org', '/download')),
                      icon: const Icon(Icons.open_in_new),
                      label: const Text('Get LocalSend'),
                    ),
                  ),
                  const Text('3. Choose the name shown on that device.'),
                  const SizedBox(height: 8),
                  if (b == null)
                    Text(checking)
                  else
                    Text('${b.items.length} files ready • ${_bytes(b.total)}'),
                  for (final d in devices.values)
                    ListTile(
                      leading: const Icon(Icons.tablet_mac),
                      title: Text(d.alias),
                      subtitle: Text(d.address),
                      onTap: b == null ? null : () => _select(d),
                    ),
                  if (devices.isEmpty)
                    const Padding(
                      padding: EdgeInsets.only(top: 14),
                      child: Text(
                        'Waiting for a device… If LocalSend is already open, close and reopen it on the receiving device.',
                      ),
                    ),
                  TextButton(
                    onPressed: () => setState(_discover),
                    child: const Text('Look again'),
                  ),
                ] else if (b != null) ...[
                  Text(
                    b.complete
                        ? 'On iPad, open the received videos in LocalSend and save them to Photos for CapCut.'
                        : working
                        ? 'Accept Studio on Windows in LocalSend. Keep both apps open.'
                        : 'Check the device name and files before sending. Accept the request on the other device.',
                  ),
                  const SizedBox(height: 12),
                  LinearProgressIndicator(
                    value: b.complete
                        ? 1
                        : math.min(.999, b.transferred / b.total),
                  ),
                  Text(
                    '$done of ${b.items.length} received • ${b.complete ? '100' : math.min(99.9, 100 * b.transferred / b.total).toStringAsFixed(1)}%',
                  ),
                  if (needsPin)
                    TextField(
                      controller: pin,
                      enabled: !working,
                      obscureText: true,
                      keyboardType: TextInputType.number,
                      maxLength: 12,
                      decoration: const InputDecoration(
                        labelText: 'LocalSend PIN',
                      ),
                    ),
                  for (final f in b.items)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(f.name),
                      subtitle: Text('${_bytes(f.bytes)} • ${_label(f)}'),
                      trailing: working
                          ? null
                          : switch (f.state) {
                              SendState.received => const Icon(
                                Icons.check_circle_outline,
                              ),
                              SendState.unconfirmed => TextButton(
                                onPressed: () => _resolve(f),
                                child: const Text('Check'),
                              ),
                              SendState.skipped => TextButton(
                                onPressed: () =>
                                    setState(() => f.state = SendState.waiting),
                                child: const Text('Queue'),
                              ),
                              _ => null,
                            },
                    ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          if (working)
            TextButton(
              onPressed: stopping
                  ? null
                  : () {
                      setState(() => stopping = true);
                      unawaited(b!.stop());
                    },
              child: Text(stopping ? 'Stopping…' : 'Stop'),
            )
          else ...[
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(b?.complete == true ? 'Done' : 'Close'),
            ),
            if (peer == null)
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Use LocalSend on this PC'),
              )
            else ...[
              TextButton(
                onPressed: () => setState(() {
                  selected = null;
                  _discover();
                }),
                child: const Text('Change device'),
              ),
              if (ready)
                FilledButton(
                  onPressed: _send,
                  child: Text(
                    done > 0 || issue != null ? 'Send remaining' : 'Send files',
                  ),
                ),
            ],
          ],
        ],
      ),
    );
  }
}
