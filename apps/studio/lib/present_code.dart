import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

/// A single text control keeps paste, deletion and VoiceOver predictable.
class PresentCode extends StatefulWidget {
  const PresentCode({super.key, required this.accept});
  final bool Function(String) accept;

  @override
  State<PresentCode> createState() => _PresentCodeState();
}

class _PresentCodeState extends State<PresentCode> {
  final controller = TextEditingController();
  final focus = FocusNode();
  bool incorrect = false;

  @override
  void dispose() {
    controller.dispose();
    focus.dispose();
    super.dispose();
  }

  void input(String text) {
    if (text.length == 5 && widget.accept(text.toLowerCase())) return;
    setState(() {
      incorrect = text.length == 5;
      if (incorrect) controller.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final length = controller.text.length;
    return PopScope(
      canPop: false,
      child: CupertinoPageScaffold(
        backgroundColor: CupertinoColors.systemBackground.resolveFrom(context),
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Enter password',
                    textAlign: TextAlign.center,
                    style: CupertinoTheme.of(context).textTheme.textStyle
                        .copyWith(
                          fontFamily: '.SF Pro Text',
                          decoration: TextDecoration.none,
                          fontSize: 28,
                          fontWeight: FontWeight.w600,
                          color: CupertinoColors.label.resolveFrom(context),
                        ),
                  ),
                  const SizedBox(height: 28),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 350),
                    child: AspectRatio(
                      aspectRatio: 5,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Row(
                            children: [
                              for (var i = 0; i < 5; i++)
                                Expanded(
                                  child: AnimatedContainer(
                                    duration: const Duration(milliseconds: 140),
                                    margin: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: CupertinoColors
                                          .secondarySystemBackground
                                          .resolveFrom(context),
                                      borderRadius: BorderRadius.circular(15),
                                      border: Border.all(
                                        width: 2,
                                        color: i == length
                                            ? CupertinoColors.activeBlue
                                                  .resolveFrom(context)
                                            : CupertinoColors.transparent,
                                      ),
                                    ),
                                    alignment: Alignment.center,
                                    child: i < length
                                        ? Container(
                                            width: 16,
                                            height: 16,
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: CupertinoColors.label
                                                  .resolveFrom(context),
                                            ),
                                          )
                                        : null,
                                  ),
                                ),
                            ],
                          ),
                          Semantics(
                            label: 'Five-letter password',
                            child: Opacity(
                              opacity: 0,
                              alwaysIncludeSemantics: true,
                              child: CupertinoTextField(
                                controller: controller,
                                focusNode: focus,
                                autofocus: true,
                                obscureText: true,
                                autocorrect: false,
                                enableSuggestions: false,
                                enableInteractiveSelection: false,
                                onTap: () => controller.selection =
                                    TextSelection.collapsed(
                                      offset: controller.text.length,
                                    ),
                                inputFormatters: [
                                  FilteringTextInputFormatter.allow(
                                    RegExp('[a-zA-Z]'),
                                  ),
                                  LengthLimitingTextInputFormatter(5),
                                ],
                                onChanged: input,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      incorrect ? 'Try again' : ' ',
                      style: CupertinoTheme.of(context).textTheme.textStyle
                          .copyWith(
                            fontFamily: '.SF Pro Text',
                            decoration: TextDecoration.none,
                            color: CupertinoColors.systemRed.resolveFrom(
                              context,
                            ),
                          ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
