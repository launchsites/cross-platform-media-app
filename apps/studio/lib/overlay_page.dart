import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'workspace_controller.dart';

/// Editing only composition settings; rendering and service feeds stay behind
/// the controller/native bridge. No UI timer fabricates a stream preview.
class OverlayPage extends StatefulWidget {
  final WorkspaceController model;
  const OverlayPage({super.key, required this.model});
  @override
  State<OverlayPage> createState() => _OverlayPageState();
}

class _OverlayPageState extends State<OverlayPage> {
  bool _working = false;
  WorkspaceController get model => widget.model;
  static const _kinds = {
    'text': 'Text',
    'image': 'Image',
    'video': 'Video',
    'browser': 'Browser',
    'chat': 'Live chat',
    'counter': 'Subscriber count',
  };
  IconData _icon(String kind) => switch (kind) {
    'image' => Icons.image_outlined,
    'video' => Icons.movie_outlined,
    'browser' => Icons.language,
    'chat' => Icons.chat_bubble_outline,
    'counter' => Icons.people_outline,
    _ => Icons.text_fields,
  };
  Future<void> _run(Future<void> Function() work) async {
    if (_working) return;
    setState(() => _working = true);
    try {
      await work();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(WorkspaceController.messageFor(e))),
        );
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  String _description(Map<String, Object?> layer) {
    final kind = layer['kind'] as String? ?? 'text';
    final content = layer['content'] as String? ?? '';
    final value = {'image', 'video'}.contains(kind)
        ? p.basename(content)
        : kind == 'browser'
        ? (Uri.tryParse(content)?.host ?? 'Configured website')
        : {'chat', 'counter'}.contains(kind)
        ? (layer['servicePlatform'] == 'youtube' ? 'YouTube' : 'Twitch')
        : content;
    return '${_kinds[kind] ?? kind}${value.isEmpty ? '' : ' · $value'}${layer['runtimeStatus'] == null ? '' : ' · ${layer['runtimeStatus']}'}';
  }

  Future<void> _edit([Map<String, Object?>? layer]) async {
    if (_working) return;
    if (layer == null && model.overlayLayers.length >= 8) return;
    var kind = layer?['kind'] as String? ?? 'text';
    var platform = layer?['servicePlatform'] as String? ?? 'youtube';
    var include = layer?['includeInRecording'] == true;
    var x = (layer?['x'] as num?)?.toDouble() ?? .03;
    var y = (layer?['y'] as num?)?.toDouble() ?? .03;
    var width = (layer?['width'] as num?)?.toDouble() ?? .35;
    var height = (layer?['height'] as num?)?.toDouble() ?? .18;
    var saving = false;
    String? error;
    final content = TextEditingController(
      text: layer?['content'] as String? ?? '',
    );
    try {
      final route = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, update) {
            final feed = kind == 'chat' || kind == 'counter';
            final file = kind == 'image' || kind == 'video';
            return PopScope(
              canPop: !saving,
              child: AlertDialog(
                title: Text(
                  layer == null ? 'Add stream layer' : 'Edit stream layer',
                ),
                content: SizedBox(
                  width: 480,
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        DropdownButtonFormField<String>(
                          initialValue: kind,
                          decoration: const InputDecoration(labelText: 'Type'),
                          items: [
                            for (final entry in _kinds.entries)
                              DropdownMenuItem(
                                value: entry.key,
                                child: Text(entry.value),
                              ),
                          ],
                          onChanged: saving || layer != null
                              ? null
                              : (value) {
                                  if (value != null) {
                                    update(() {
                                      kind = value;
                                      content.clear();
                                      error = null;
                                    });
                                  }
                                },
                        ),
                        if (layer != null)
                          const Padding(
                            padding: EdgeInsets.only(top: 8),
                            child: Text(
                              'To change this layer’s type, remove it and add a new one.',
                            ),
                          ),
                        const SizedBox(height: 16),
                        if (file) ...[
                          InputDecorator(
                            decoration: InputDecoration(
                              labelText: kind == 'image' ? 'Image' : 'Video',
                            ),
                            child: Text(
                              content.text.isEmpty
                                  ? 'No file selected'
                                  : p.basename(content.text),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: saving
                                ? null
                                : () async {
                                    final selected = await openFile(
                                      acceptedTypeGroups: [
                                        XTypeGroup(
                                          label: kind == 'image'
                                              ? 'Images'
                                              : 'Videos',
                                          extensions: kind == 'image'
                                              ? [
                                                  'png',
                                                  'jpg',
                                                  'jpeg',
                                                  'webp',
                                                  'gif',
                                                ]
                                              : [
                                                  'mp4',
                                                  'mov',
                                                  'm4v',
                                                  'mkv',
                                                  'webm',
                                                ],
                                        ),
                                      ],
                                    );
                                    if (selected != null &&
                                        dialogContext.mounted) {
                                      update(
                                        () => content.text = selected.path,
                                      );
                                    }
                                  },
                            icon: const Icon(Icons.folder_open),
                            label: const Text('Choose file'),
                          ),
                          const Text(
                            'Video sound stays off. Animated content adds graphics work.',
                          ),
                        ] else if (feed) ...[
                          DropdownButtonFormField<String>(
                            initialValue: platform,
                            decoration: const InputDecoration(
                              labelText: 'Connected service',
                            ),
                            items: const [
                              DropdownMenuItem(
                                value: 'youtube',
                                child: Text('YouTube'),
                              ),
                              DropdownMenuItem(
                                value: 'twitch',
                                child: Text('Twitch'),
                              ),
                            ],
                            onChanged: saving
                                ? null
                                : (value) {
                                    if (value != null) {
                                      update(() => platform = value);
                                    }
                                  },
                          ),
                          const SizedBox(height: 8),
                          const Text(
                            'Connect this account in Streaming settings and allow the requested chat or counter access first. Live updates need the app to stay open.',
                          ),
                          if (kind == 'counter') ...[
                            const SizedBox(height: 12),
                            TextField(
                              controller: content,
                              enabled: !saving,
                              maxLength: 80,
                              decoration: const InputDecoration(
                                labelText: 'Label (optional)',
                                hintText: 'Subscribers',
                              ),
                            ),
                          ],
                        ] else ...[
                          TextField(
                            controller: content,
                            enabled: !saving,
                            autocorrect: kind != 'browser',
                            keyboardType: kind == 'browser'
                                ? TextInputType.url
                                : TextInputType.multiline,
                            minLines: kind == 'text' ? 2 : 1,
                            maxLines: kind == 'text' ? 4 : 2,
                            maxLength: kind == 'text' ? 512 : 2048,
                            decoration: InputDecoration(
                              labelText: kind == 'browser'
                                  ? 'HTTPS overlay address'
                                  : 'Text',
                            ),
                          ),
                          if (kind == 'browser')
                            const Text(
                              'The browser connects to the site you choose. Its sound stays off.',
                            ),
                        ],
                        const SizedBox(height: 16),
                        Text(
                          'Position and size',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        _slider(
                          'Across',
                          x,
                          0,
                          math.max(0, 1 - width),
                          saving ? null : (v) => update(() => x = v),
                        ),
                        _slider(
                          'Down',
                          y,
                          0,
                          math.max(0, 1 - height),
                          saving ? null : (v) => update(() => y = v),
                        ),
                        _slider(
                          'Width',
                          width,
                          .1,
                          .9,
                          saving
                              ? null
                              : (v) => update(() {
                                  width = v;
                                  x = math.min(x, 1 - width);
                                }),
                        ),
                        _slider(
                          'Height',
                          height,
                          .06,
                          .6,
                          saving
                              ? null
                              : (v) => update(() {
                                  height = v;
                                  y = math.min(y, 1 - height);
                                }),
                        ),
                        if (Platform.isWindows)
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text(
                              'Also include in saved recordings',
                            ),
                            subtitle: const Text(
                              'Leave off to keep editable gameplay clean.',
                            ),
                            value: include,
                            onChanged: saving
                                ? null
                                : (v) => update(() => include = v ?? false),
                          ),
                        if (error != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(
                              error!,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: saving
                        ? null
                        : () => Navigator.of(dialogContext).pop(),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: saving
                        ? null
                        : () async {
                            final value = content.text.trim();
                            if (!feed && value.isEmpty) {
                              update(
                                () => error = 'Choose content for this layer.',
                              );
                              return;
                            }
                            if (kind == 'browser') {
                              final uri = Uri.tryParse(value);
                              if (uri == null ||
                                  uri.scheme != 'https' ||
                                  uri.host.isEmpty ||
                                  uri.userInfo.isNotEmpty) {
                                update(
                                  () => error = 'Enter a valid HTTPS address.',
                                );
                                return;
                              }
                            }
                            update(() {
                              saving = true;
                              error = null;
                            });
                            try {
                              await model.applyOverlay(
                                kind,
                                value,
                                includeInRecording:
                                    Platform.isWindows && include,
                                x: x,
                                y: y,
                                width: width,
                                height: height,
                                layerId: layer?['id'] as String?,
                                servicePlatform: feed ? platform : null,
                              );
                              if (dialogContext.mounted) {
                                Navigator.of(dialogContext).pop();
                              }
                            } catch (e) {
                              if (dialogContext.mounted) {
                                update(() {
                                  saving = false;
                                  error = WorkspaceController.messageFor(e);
                                });
                              }
                            }
                          },
                    child: Text(saving ? 'Applying…' : 'Apply layer'),
                  ),
                ],
              ),
            );
          },
        ),
      );
      await Navigator.of(context, rootNavigator: true).push(route);
      // A pop result precedes its reverse animation. Keep the controller alive
      // until the outgoing dialog has actually left the widget tree.
      await route.completed;
    } finally {
      content.dispose();
    }
  }

  Widget _slider(
    String label,
    double value,
    double minimum,
    double maximum,
    ValueChanged<double>? changed,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Text('$label · ${(value * 100).round()}%'),
      ),
      Slider(
        value: value.clamp(minimum, maximum),
        min: minimum,
        max: maximum,
        label: '${(value * 100).round()}%',
        semanticFormatterCallback: (v) => '${(v * 100).round()} percent',
        onChanged: changed,
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: model,
    builder: (context, _) {
      final layers = model.overlayLayers;
      return Scaffold(
        appBar: AppBar(
          title: const Text('Stream overlays'),
          actions: [
            if (layers.isNotEmpty)
              IconButton(
                tooltip: 'Remove all layers',
                onPressed: _working ? null : () => _run(model.removeOverlay),
                icon: const Icon(Icons.layers_clear_outlined),
              ),
          ],
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 800),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Make the stream yours',
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                    const SizedBox(height: 10),
                    const Text(
                      'Layer text, images, video or connected live feeds over your stream. Saved gameplay stays clean unless you explicitly include a layer. Video and browser sound stays off.',
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '${layers.length} of 8 layers · bottom to top',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 24),
                    if (layers.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 32),
                        child: Text(
                          'No overlays yet. Add one when you are ready.',
                        ),
                      ),
                    for (var i = 0; i < layers.length; i++) ...[
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          _icon(layers[i]['kind'] as String? ?? 'text'),
                        ),
                        title: Text(
                          _description(layers[i]),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          layers[i]['includeInRecording'] == true
                              ? 'Stream and saved recordings'
                              : 'Stream only',
                        ),
                        onTap: _working ? null : () => _edit(layers[i]),
                      ),
                      Wrap(
                        spacing: 8,
                        children: [
                          TextButton.icon(
                            onPressed: _working || i == 0
                                ? null
                                : () => _run(
                                    () => model.moveOverlayLayer(
                                      layers[i]['id'] as String,
                                      -1,
                                    ),
                                  ),
                            icon: const Icon(Icons.arrow_downward, size: 18),
                            label: const Text('Move lower'),
                          ),
                          TextButton.icon(
                            onPressed: _working || i == layers.length - 1
                                ? null
                                : () => _run(
                                    () => model.moveOverlayLayer(
                                      layers[i]['id'] as String,
                                      1,
                                    ),
                                  ),
                            icon: const Icon(Icons.arrow_upward, size: 18),
                            label: const Text('Move higher'),
                          ),
                          TextButton.icon(
                            onPressed: _working ? null : () => _edit(layers[i]),
                            icon: const Icon(Icons.edit_outlined, size: 18),
                            label: const Text('Edit'),
                          ),
                          TextButton.icon(
                            onPressed: _working
                                ? null
                                : () => _run(
                                    () => model.removeOverlayLayer(
                                      layers[i]['id'] as String,
                                    ),
                                  ),
                            icon: const Icon(Icons.close, size: 18),
                            label: const Text('Remove'),
                          ),
                        ],
                      ),
                      const Divider(height: 24),
                    ],
                    FilledButton.icon(
                      onPressed: _working || layers.length >= 8
                          ? null
                          : () => _edit(),
                      icon: const Icon(Icons.add),
                      label: const Text('Add layer'),
                    ),
                    if (_working)
                      const Padding(
                        padding: EdgeInsets.only(top: 16),
                        child: LinearProgressIndicator(),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
