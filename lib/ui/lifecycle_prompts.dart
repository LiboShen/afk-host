/// The three confirmations that distinguish AFK's terminal lifecycle verbs.
///
/// Close detaches a viewer, End Session kills one PTY, and Quit ends every
/// session. They read as a set because they are only understandable as a set:
/// the copy for each one is what tells the user it is not one of the others.
/// Pure presentation — callers decide when a prompt is warranted and what to
/// do with the answer.
library;

import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// The user's answer to the close notice: whether to go ahead with closing,
/// and whether to stop being told.
typedef CloseNoticeChoice = ({bool proceed, bool dontShowAgain});

/// Explain once that closing the window leaves sessions running. Dismissing
/// the dialog by any other means keeps the window open, which is the reading
/// that never costs the user a session they meant to keep.
Future<CloseNoticeChoice> showCloseWindowNotice(BuildContext context) async {
  var dontShowAgain = false;
  final proceed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Keep terminal sessions running?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Closing this window keeps your terminal sessions running and '
            'available from AFK and your paired devices.',
          ),
          const SizedBox(height: 12),
          StatefulBuilder(
            builder: (context, setState) => _DontShowAgainCheckbox(
              value: dontShowAgain,
              onChanged: (value) => setState(() => dontShowAgain = value),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Keep Running'),
        ),
      ],
    ),
  );
  return (proceed: proceed ?? false, dontShowAgain: dontShowAgain);
}

/// Warn that quitting ends every live session. [sessionCount] is always at
/// least one: with nothing running there is nothing to warn about.
Future<bool> showQuitWarning(
  BuildContext context, {
  required int sessionCount,
}) async {
  final plural = sessionCount == 1 ? 'session' : 'sessions';
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('Quit AFK and end $sessionCount terminal $plural?'),
      content: const Text(
        'Running shells, commands, and agents in AFK Terminal will stop.',
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: AppColors.destructive),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Quit & End Sessions'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

/// Confirm ending one session by name, because it kills that PTY and anything
/// running under it.
Future<bool> showEndSessionConfirmation(
  BuildContext context, {
  required String sessionTitle,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('End “$sessionTitle”?'),
      content: const Text(
        'This stops the shell and any commands or agents running in '
        'this terminal.',
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: AppColors.destructive),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('End Session'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

/// Checkbox with a label that is itself part of the hit target, so the
/// preference is as easy to set with a pointer as with the keyboard.
class _DontShowAgainCheckbox extends StatelessWidget {
  final bool value;
  final ValueChanged<bool> onChanged;

  const _DontShowAgainCheckbox({required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    // Merged so assistive technology reads one checkbox with its label,
    // rather than a control and a stray line of text beside it.
    return MergeSemantics(
      child: InkWell(
        onTap: () => onChanged(!value),
        borderRadius: BorderRadius.circular(4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Checkbox(
              value: value,
              onChanged: (checked) => onChanged(checked ?? false),
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            const SizedBox(width: 6),
            const Text('Don’t show this again'),
          ],
        ),
      ),
    );
  }
}
