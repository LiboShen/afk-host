/// Button behaviour without Material ink, for the host window's own chrome.
///
/// Gives pointer and keyboard activation, hover and focus callbacks, and
/// button semantics, while leaving all painting to the caller.
///
/// A ripple is wrong for native-styled desktop chrome, and its animation would
/// also keep a ticker alive — which is enough, paired with the terminal
/// emulator's idle scrollback-compression task, to starve Flutter's idle task
/// queue.
library;

import 'package:flutter/widgets.dart';

class Pressable extends StatelessWidget {
  final Widget child;
  final VoidCallback onPressed;
  final ValueChanged<bool> onHoverChanged;
  final ValueChanged<bool> onFocusChanged;
  final String? semanticLabel;

  const Pressable({
    super.key,
    required this.child,
    required this.onPressed,
    required this.onHoverChanged,
    required this.onFocusChanged,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: semanticLabel,
      onTap: onPressed,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
        onShowHoverHighlight: onHoverChanged,
        onShowFocusHighlight: onFocusChanged,
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) => onPressed(),
          ),
        },
        child: GestureDetector(
          onTap: onPressed,
          behavior: HitTestBehavior.opaque,
          child: child,
        ),
      ),
    );
  }
}
