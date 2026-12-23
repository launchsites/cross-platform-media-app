import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Only translates commands into actions on already visible Flutter controls.
/// There is deliberately no controller shortcut to start recording or go live.
class ControllerNavigation extends StatefulWidget {
  const ControllerNavigation({
    super.key,
    required this.child,
    required this.onTab,
    required this.onBack,
  });

  final Widget child;
  final ValueChanged<int> onTab;
  final VoidCallback onBack;

  @override
  State<ControllerNavigation> createState() => _ControllerNavigationState();
}

class _ControllerNavigationState extends State<ControllerNavigation>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('media_workspace/controller');
  static const _directions = {
    'left': TraversalDirection.left,
    'right': TraversalDirection.right,
    'up': TraversalDirection.up,
    'down': TraversalDirection.down,
  };
  FocusNode? _target;
  OverlayEntry? _outline;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _channel.setMethodCallHandler(_receive);
    FocusManager.instance.addListener(_focusChanged);
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    WidgetsBinding.instance.removeObserver(this);
    FocusManager.instance.removeListener(_focusChanged);
    _clear();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _clear();
  }

  @override
  void didChangeMetrics() => _clear();

  void _clear() {
    _generation++;
    _target = null;
    _outline?.remove();
    _outline?.dispose();
    _outline = null;
  }

  void _focusChanged() {
    if (_target != null && _target != FocusManager.instance.primaryFocus) {
      _clear();
    }
  }

  Future<void> _receive(MethodCall call) async {
    if (!mounted ||
        call.method != 'input' ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    final command = call.arguments;
    final focus = FocusManager.instance.primaryFocus;
    final route = ModalRoute.of(context);
    final current = route?.isCurrent == true;
    if (command == 'back') {
      _clear();
      if (!current) {
        await Navigator.of(context).maybePop();
      } else if (focus?.context
              ?.findAncestorWidgetOfExactType<EditableText>() !=
          null) {
        focus?.unfocus();
      } else {
        widget.onBack();
      }
      return;
    }
    if (command == 'nextTab' || command == 'previousTab') {
      if (current) {
        _clear();
        if (focus is! FocusScopeNode) focus?.unfocus();
        widget.onTab(command == 'nextTab' ? 1 : -1);
      }
      return;
    }
    if (command == 'accept') {
      // A stale focus left behind by touch, switching apps or closing a dialog
      // must never activate a control. Require an explicit navigation first.
      final active = focus?.context;
      if (focus == null ||
          focus != _target ||
          active == null ||
          !active.mounted ||
          ModalRoute.of(active)?.isCurrent != true) {
        return;
      }
      _clear();
      Actions.maybeInvoke(active, const ActivateIntent());
      return;
    }
    final direction = _directions[command];
    if (direction == null || focus == null) return;
    _clear();
    final generation = _generation;
    if (focus is FocusScopeNode || focus.context == null) {
      focus.nextFocus();
    } else {
      focus.focusInDirection(direction);
    }
    await Future<void>.microtask(() {});
    if (!mounted || generation != _generation) return;
    final next = FocusManager.instance.primaryFocus;
    final active = next?.context;
    if (next == null ||
        next is FocusScopeNode ||
        active == null ||
        !active.mounted ||
        ModalRoute.of(active)?.isCurrent != true) {
      return;
    }
    await Scrollable.ensureVisible(
      active,
      alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
    );
    if (!mounted ||
        generation != _generation ||
        !active.mounted ||
        !next.hasPrimaryFocus) {
      return;
    }
    await Scrollable.ensureVisible(
      active,
      alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          generation != _generation ||
          !active.mounted ||
          !next.hasPrimaryFocus ||
          ModalRoute.of(active)?.isCurrent != true) {
        return;
      }
      final overlay = Overlay.of(context);
      final box = overlay.context.findRenderObject()! as RenderBox;
      final rect = next.rect.shift(-box.localToGlobal(Offset.zero));
      if (!rect.isFinite ||
          rect.isEmpty ||
          !(Offset.zero & box.size).overlaps(rect)) {
        return;
      }
      _target = next;
      _outline = OverlayEntry(
        builder: (context) => Positioned.fromRect(
          rect: rect.inflate(3),
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(15),
                border: Border.all(
                  color: Theme.of(context).colorScheme.primary,
                  width: 4,
                ),
              ),
            ),
          ),
        ),
      );
      overlay.insert(_outline!);
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => _clear(),
    onPointerSignal: (_) => _clear(),
    child: widget.child,
  );
}
