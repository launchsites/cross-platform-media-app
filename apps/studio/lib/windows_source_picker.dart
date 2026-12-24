import 'package:material_ui/material_ui.dart';
import 'package:studio_core/studio_core.dart';

// OBS offers ordinary windows in its game capture list too. A browser tab
// named after a game must never appear as that game. Read the executable
// field of OBS's title:class:executable value, never search the title.
const _games = {
  'fortniteclient-win64-shipping.exe': 'Fortnite',
  'rocketleague.exe': 'Rocket League',
  'minecraft.windows.exe': 'Minecraft',
  'minecraft.exe': 'Minecraft',
  'robloxplayerbeta.exe': 'Roblox',
  'valorant-win64-shipping.exe': 'Valorant',
  'cs2.exe': 'Counter-Strike 2',
  'r5apex.exe': 'Apex Legends',
  'overwatch.exe': 'Overwatch 2',
  'league of legends.exe': 'League of Legends',
  'gta5.exe': 'Grand Theft Auto V',
  'gta5_enhanced.exe': 'Grand Theft Auto V',
  'fallguys_client_game.exe': 'Fall Guys',
  'among us.exe': 'Among Us',
  'terraria.exe': 'Terraria',
  'stardew valley.exe': 'Stardew Valley',
  'ts4_x64.exe': 'The Sims 4',
};

String? _gameName(CaptureSource source) {
  if (source.kind != SourceKind.game) return null;
  final parts = source.id.split(':');
  if (parts.length < 4 || parts.first != 'game') return null;
  final executable = parts.last.trim().toLowerCase();
  if ((executable == 'javaw.exe' || executable == 'java.exe') &&
      RegExp(r'^Minecraft(?:\s|$)', caseSensitive: false).hasMatch(parts[1])) {
    return 'Minecraft';
  }
  return _games[executable];
}

String windowsSourceLabel(CaptureSource source) =>
    _gameName(source) ?? source.name;

class WindowsSourcePicker extends StatelessWidget {
  const WindowsSourcePicker({
    required this.sources,
    required this.onRefresh,
    super.key,
  });
  final List<CaptureSource> sources;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final displays = sources
        .where((s) => s.kind == SourceKind.display)
        .toList();
    final games = sources.where((s) => _gameName(s) != null).toList()
      ..sort((a, b) => windowsSourceLabel(a).compareTo(windowsSourceLabel(b)));
    final otherGames = sources
        .where((s) => s.kind == SourceKind.game && _gameName(s) == null)
        .toList();
    final windows = sources.where((s) => s.kind == SourceKind.window).toList();
    final devices = sources
        .where((s) => s.kind == SourceKind.captureCard)
        .toList();
    Widget option(
      CaptureSource s,
      IconData icon,
      String label, {
      String? hint,
    }) => ListTile(
      leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
      title: Text(label),
      subtitle: hint == null ? null : Text(hint),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => Navigator.pop(context, s),
    );
    Widget more(String title, IconData icon, List<CaptureSource> entries) =>
        ExpansionTile(
          title: Text(title),
          leading: Icon(icon),
          children: [for (final s in entries) option(s, icon, s.name)],
        );
    return SimpleDialog(
      title: const Text('What do you want to record?'),
      contentPadding: const EdgeInsets.fromLTRB(8, 16, 8, 8),
      children: [
        const SizedBox(width: 420),
        for (final s in displays)
          option(
            s,
            Icons.desktop_windows_outlined,
            'Whole screen',
            hint: displays.length == 1
                ? 'Includes everything you see, even notifications.'
                : s.name,
          ),
        for (final s in games)
          option(
            s,
            Icons.sports_esports_outlined,
            windowsSourceLabel(s),
            hint:
                games
                        .where(
                          (g) => windowsSourceLabel(g) == windowsSourceLabel(s),
                        )
                        .length >
                    1
                ? s.name
                : null,
          ),
        if (games.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Text('Open your game, then refresh this list.'),
          ),
        if (otherGames.isNotEmpty)
          more('Other games', Icons.sports_esports_outlined, otherGames),
        if (windows.isNotEmpty) more('Other apps', Icons.apps, windows),
        if (devices.isNotEmpty)
          more('Capture cards', Icons.videocam_outlined, devices),
        OverflowBar(
          alignment: MainAxisAlignment.end,
          children: [
            TextButton.icon(
              onPressed: onRefresh,
              icon: const Icon(Icons.refresh),
              label: const Text('Refresh'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ],
    );
  }
}
