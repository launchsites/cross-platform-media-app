import 'package:material_ui/material_ui.dart';
import 'package:studio_stream_services/studio_stream_services.dart';
import 'package:studio_telegram/studio_telegram.dart';
import 'account_connections.dart';
import 'workspace_controller.dart';

/// User-facing account consent and authentication, outside ordinary recording.
class ConnectionsPage extends StatefulWidget {
  const ConnectionsPage({super.key, required this.model});
  final WorkspaceController model;
  @override
  State<ConnectionsPage> createState() => _ConnectionsPageState();
}

class _ConnectionsPageState extends State<ConnectionsPage> {
  final input = TextEditingController();
  bool busy = false;
  String? error;
  TelegramAuthorizationStage? _stage;
  AccountConnections? _observedConnections;
  @override
  void initState() {
    super.initState();
    widget.model.addListener(_modelChanged);
    _bindConnections();
  }

  void _bindConnections() {
    final next = widget.model.connections;
    if (identical(next, _observedConnections)) return;
    _observedConnections?.removeListener(_changed);
    _observedConnections = next;
    next?.addListener(_changed);
  }

  void _modelChanged() {
    if (!mounted) return;
    _bindConnections();
    _changed();
  }

  @override
  void didUpdateWidget(ConnectionsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.model, widget.model)) {
      oldWidget.model.removeListener(_modelChanged);
      widget.model.addListener(_modelChanged);
      _bindConnections();
    }
  }

  void _changed() {
    if (!mounted) return;
    final next = widget.model.connections?.telegram?.authorization.stage;
    if (_stage != next) {
      input.clear();
      _stage = next;
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.model.removeListener(_modelChanged);
    _observedConnections?.removeListener(_changed);
    input.clear();
    input.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => error = WorkspaceController.messageFor(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final connections = widget.model.connections;
    return Scaffold(
      appBar: AppBar(title: const Text('Connected accounts')),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          if (error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          Text(
            'Telegram sharing',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 8),
          const Text(
            'Connect your own account to share ordinary files in a private destination you choose. Automatic sharing stays off until you enable it for the workspace. Your recordings remain on this device.',
          ),
          const SizedBox(height: 16),
          if (connections == null)
            const Text('Finish opening the workspace first.')
          else if (!connections.telegramConfigured) ...[
            _unavailable(
              'Telegram sharing is unavailable in this build. Local recording and workspace folders remain available.',
            ),
            const Align(
              alignment: Alignment.centerLeft,
              child: FilledButton(
                onPressed: null,
                child: Text('Connect Telegram'),
              ),
            ),
          ] else if (connections.telegramConnecting) ...[
            const Text('Connecting to Telegram…'),
            TextButton(
              onPressed: () async {
                try {
                  await connections.disconnectTelegram();
                } catch (e) {
                  if (mounted) {
                    setState(() => error = WorkspaceController.messageFor(e));
                  }
                }
              },
              child: const Text('Cancel Telegram sign-in'),
            ),
          ] else if (connections.telegram == null)
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton(
                onPressed: busy ? null : () => run(connections.connectTelegram),
                child: const Text('Connect Telegram'),
              ),
            )
          else
            ..._telegram(connections.telegram!),
          if (connections?.telegramError != null)
            Text(connections!.telegramError!),
          const SizedBox(height: 32),
          Text(
            'Streaming accounts',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const Text(
            'Use the platform’s browser sign-in. Passwords are entered only on its official page; account tokens stay in secure device storage.',
          ),
          for (final platform in StreamPlatform.values) ...[
            const SizedBox(height: 16),
            if (connections != null) _stream(platform),
          ],
          if (connections?.authorizing == true)
            TextButton(
              onPressed: connections!.cancelAuthorization,
              child: const Text('Cancel account sign-in'),
            ),
          if (busy)
            const Padding(
              padding: EdgeInsets.all(16),
              child: LinearProgressIndicator(),
            ),
        ],
      ),
    );
  }

  List<Widget> _telegram(TelegramAccount account) {
    final state = account.authorization;
    if (account.ready) {
      return [
        const Text('Connected to your personal account.'),
        Wrap(
          spacing: 12,
          children: [
            FilledButton(
              onPressed: busy
                  ? null
                  : () => run(() async {
                      final destinations = await account
                          .listPrivateDestinations();
                      if (!mounted) return;
                      final selected = await showDialog<TelegramDestination>(
                        context: context,
                        builder: (context) => SimpleDialog(
                          title: const Text('Private sharing destination'),
                          children: [
                            if (destinations.isEmpty)
                              const Padding(
                                padding: EdgeInsets.all(24),
                                child: Text(
                                  'No writable private destinations were found. Set up a private channel in Telegram, then try again.',
                                ),
                              ),
                            for (final destination in destinations.where(
                              (d) => d.canPost,
                            ))
                              SimpleDialogOption(
                                onPressed: () =>
                                    Navigator.pop(context, destination),
                                child: Text(destination.title),
                              ),
                          ],
                        ),
                      );
                      if (selected != null && mounted) {
                        await widget.model.selectTelegramDestination(selected);
                      }
                    }),
              child: const Text('Choose private destination'),
            ),
            TextButton(
              onPressed: busy
                  ? null
                  : () => run(() async {
                      final accepted = await showDialog<bool>(
                        context: context,
                        builder: (c) => AlertDialog(
                          title: const Text('Disconnect Telegram?'),
                          content: const Text(
                            'Pending sharing will wait for you to reconnect. Local recordings and already shared files are kept.',
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(c, false),
                              child: const Text('Keep connected'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(c, true),
                              child: const Text('Disconnect'),
                            ),
                          ],
                        ),
                      );
                      if (accepted == true && mounted) {
                        await widget.model.connections!.disconnectTelegram();
                      }
                    }),
              child: const Text('Disconnect'),
            ),
          ],
        ),
      ];
    }
    final prompt = switch (state.stage) {
      TelegramAuthorizationStage.phoneNumber =>
        'Phone number, including country code',
      TelegramAuthorizationStage.code => 'Telegram verification code',
      TelegramAuthorizationStage.password =>
        'Telegram two-step verification password',
      TelegramAuthorizationStage.emailAddress =>
        'Email address requested by Telegram',
      TelegramAuthorizationStage.emailCode => 'Email verification code',
      _ => null,
    };
    return [
      if (prompt != null) ...[
        TextField(
          controller: input,
          autofocus: true,
          maxLength: 256,
          obscureText: state.stage == TelegramAuthorizationStage.password,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: prompt,
            helperText: state.stage == TelegramAuthorizationStage.password
                ? state.passwordHint
                : state.emailPattern,
          ),
          onSubmitted: (_) => busy ? null : run(() => _submit(account)),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
            onPressed: busy ? null : () => run(() => _submit(account)),
            child: const Text('Continue'),
          ),
        ),
        if (state.canResend)
          TextButton(
            onPressed: busy ? null : () => run(account.resendCode),
            child: const Text('Request another code'),
          ),
      ] else
        Text(switch (state.stage) {
          TelegramAuthorizationStage.registration =>
            'Finish setting up your account in the official Telegram app, then reconnect here.',
          TelegramAuthorizationStage.otherDeviceConfirmation =>
            'Confirm this sign-in on your other Telegram device, or sign in using your phone number.',
          TelegramAuthorizationStage.premiumRequired =>
            'Telegram requires another authentication method for this account. Open the official Telegram app for instructions.',
          TelegramAuthorizationStage.closed =>
            'The Telegram connection closed. Reconnect your account.',
          _ => 'Connecting to Telegram…',
        }),
      if ({
        TelegramAuthorizationStage.closed,
        TelegramAuthorizationStage.unsupported,
      }.contains(state.stage))
        TextButton(
          onPressed: busy
              ? null
              : () => run(widget.model.connections!.connectTelegram),
          child: const Text('Reconnect Telegram'),
        ),
      TextButton(
        onPressed: busy
            ? null
            : () => run(widget.model.connections!.disconnectTelegram),
        child: const Text('Cancel Telegram sign-in'),
      ),
      if (state.error != null) Text(state.error!),
    ];
  }

  Future<void> _submit(TelegramAccount account) async {
    final value = input.text;
    input.clear(); // Never retain an authentication secret through async work.
    switch (account.authorization.stage) {
      case TelegramAuthorizationStage.phoneNumber:
        await account.submitPhoneNumber(value.trim());
      case TelegramAuthorizationStage.code:
        await account.submitCode(value.trim());
      case TelegramAuthorizationStage.password:
        await account.submitPassword(value);
      case TelegramAuthorizationStage.emailAddress:
        await account.submitEmailAddress(value.trim());
      case TelegramAuthorizationStage.emailCode:
        await account.submitEmailCode(value.trim());
      default:
        throw StateError('Wait for Telegram’s next sign-in step.');
    }
  }

  Widget _stream(StreamPlatform platform) {
    final connections = widget.model.connections!;
    final account = connections.account(platform);
    final label = platform == StreamPlatform.youtube ? 'YouTube' : 'Twitch';
    final configured = connections.configured(platform);
    return ExpansionTile(
      title: Text(label),
      subtitle: Text(
        configured
            ? account?.displayName ?? 'Not connected'
            : 'Unavailable in this build',
      ),
      children: [
        if (!configured)
          Padding(
            padding: const EdgeInsets.all(16),
            child: _unavailable(
              '$label account sign-in is unavailable in this build. Manual stream keys remain available in Streaming settings.',
            ),
          ),
        if (configured)
          for (final entry in const {
            'readChat': 'Read live chat for an overlay',
            'readSubscribers': 'Read subscriber counts for an overlay',
            'readKey': 'Import my streaming connection',
          }.entries)
            CheckboxListTile(
              title: Text(entry.value),
              value:
                  widget.model.database?.readSetting(
                    'stream.${entry.key}.${platform.name}',
                  ) ==
                  true,
              onChanged: busy || connections.authorizing
                  ? null
                  : (value) => run(() async {
                      bool read(String key) => key == entry.key
                          ? value == true
                          : widget.model.database?.readSetting(
                                  'stream.$key.${platform.name}',
                                ) ==
                                true;
                      await connections.setStreamPermissions(
                        platform,
                        chat: read('readChat'),
                        subscribers: read('readSubscribers'),
                        ingest: read('readKey'),
                      );
                    }),
            ),
        Wrap(
          spacing: 8,
          children: [
            FilledButton(
              onPressed: busy || connections.authorizing || !configured
                  ? null
                  : () => run(() => connections.connectStream(platform)),
              child: Text(
                account == null ? 'Connect $label' : 'Reconnect $label',
              ),
            ),
            if (account != null) ...[
              TextButton(
                onPressed: busy ? null : () => run(() => _title(platform)),
                child: const Text('Change stream title'),
              ),
              TextButton(
                onPressed: busy ? null : () => run(() => _import(platform)),
                child: const Text('Use this account for streaming'),
              ),
              TextButton(
                onPressed: busy
                    ? null
                    : () => run(() => connections.disconnectStream(platform)),
                child: const Text('Disconnect'),
              ),
            ],
          ],
        ),
        if (connections.serviceErrors[platform] != null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(connections.serviceErrors[platform]!),
          ),
      ],
    );
  }

  Future<void> _import(StreamPlatform platform) async {
    String? id;
    if (platform == StreamPlatform.youtube) {
      final broadcasts = await widget.model.connections!
          .service(platform)!
          .broadcasts();
      if (!mounted) return;
      id = await showDialog<String>(
        context: context,
        builder: (c) => SimpleDialog(
          title: const Text('Choose your streaming broadcast'),
          children: [
            if (broadcasts.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Create a broadcast and connect a stream in YouTube Studio first.',
                ),
              ),
            for (final b in broadcasts.where((b) => b.boundStreamId != null))
              SimpleDialogOption(
                onPressed: () => Navigator.pop(c, b.id),
                child: Text(b.title),
              ),
          ],
        ),
      );
      if (id == null || !mounted) return;
    }
    await widget.model.importStreamConnection(platform, broadcastId: id);
  }

  Future<void> _title(StreamPlatform platform) async {
    final client = widget.model.connections!.service(platform)!;
    final broadcasts = await client.broadcasts();
    if (!mounted) return;
    ServiceBroadcast? selected;
    if (platform == StreamPlatform.youtube) {
      selected = await showDialog<ServiceBroadcast>(
        context: context,
        builder: (c) => SimpleDialog(
          title: const Text('Choose your broadcast'),
          children: [
            if (broadcasts.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Create a scheduled or live broadcast in YouTube first.',
                ),
              ),
            for (final b in broadcasts)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(c, b),
                child: Text(b.title),
              ),
          ],
        ),
      );
      if (selected == null || !mounted) return;
    }
    if (platform == StreamPlatform.twitch) selected = broadcasts.firstOrNull;
    final title = TextEditingController(text: selected?.title ?? '');
    final route = DialogRoute<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Stream title'),
        content: TextField(
          controller: title,
          autofocus: true,
          maxLength: platform == StreamPlatform.twitch ? 140 : 100,
          decoration: const InputDecoration(labelText: 'Title'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Update title'),
          ),
        ],
      ),
    );
    try {
      final accepted = await Navigator.of(
        context,
        rootNavigator: true,
      ).push(route);
      final value = title.text;
      await route.completed;
      if (accepted == true && mounted) {
        await client.updateTitle(value, broadcastId: selected?.id);
      }
    } finally {
      // The pop result resolves before the outgoing route stops rendering its
      // TextField. Retain the controller until that transition is complete.
      await route.completed;
      title.dispose();
    }
  }

  Widget _unavailable(String message) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(message),
      TextButton(
        onPressed: () => showDialog<void>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('About this build'),
            content: const SingleChildScrollView(
              child: Text(
                'The app distributor must register its account integrations and include the supported native libraries. Install an account-enabled build to connect here. You do not need to enter developer IDs or application credentials.',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('Done'),
              ),
            ],
          ),
        ),
        child: const Text('Build setup details'),
      ),
    ],
  );
}
