/// Recovery screen shown when the host identity cannot be loaded at startup,
/// so an identity failure is explained instead of leaving a silent process.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/device_storage.dart';
import '../theme/app_theme.dart';

/// Explains an [IdentityKeyException] and offers only the recoveries that can
/// help: retrying for unavailable storage, and an explicit reset otherwise.
class IdentityRecoveryView extends StatefulWidget {
  const IdentityRecoveryView({
    super.key,
    required this.error,
    required this.pairedPhoneCount,
    required this.onRetry,
    required this.onReset,
    required this.onQuit,
    this.onOpenLog,
  });

  final IdentityKeyException error;
  final int pairedPhoneCount;

  /// Reruns identity loading. Completes when the attempt is over.
  final Future<void> Function() onRetry;

  /// Replaces the identity. Only offered after the user confirms.
  final Future<void> Function() onReset;
  final VoidCallback onQuit;
  final VoidCallback? onOpenLog;

  @override
  State<IdentityRecoveryView> createState() => _IdentityRecoveryViewState();
}

class _IdentityRecoveryViewState extends State<IdentityRecoveryView> {
  bool _busy = false;

  bool get _offersReset => widget.error.problem != IdentityProblem.unavailable;

  String get _explanation => switch (widget.error.problem) {
    IdentityProblem.unavailable =>
      'AFK Host needs access to its key in your Keychain. Unlock your '
          'Keychain, or allow access when macOS asks, then try again.',
    IdentityProblem.missing || IdentityProblem.mismatch =>
      'AFK Host couldn\'t find the key that '
          'identifies this Mac to your paired phones.',
    IdentityProblem.corrupt => 'AFK Host\'s saved key is damaged.',
  };

  String get _problemSummary => switch (widget.error.problem) {
    IdentityProblem.unavailable => 'Keychain unavailable',
    IdentityProblem.missing => 'Saved key is missing',
    IdentityProblem.mismatch => 'Saved key doesn\'t match this Mac\'s identity',
    IdentityProblem.corrupt => 'Saved key data is damaged',
  };

  String get _pairedSummary => switch (widget.pairedPhoneCount) {
    0 => 'No paired phones',
    1 => '1 paired phone',
    final count => '$count paired phones',
  };

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmReset() async {
    final count = widget.pairedPhoneCount;
    final consequence = count == 0
        ? 'This Mac will get a new identity.'
        : 'Your $_pairedSummaryLower will be removed and need to be paired '
              'again.';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reset this Mac\'s identity?'),
        content: Text('$consequence The old key is kept as a backup.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: TextButton.styleFrom(foregroundColor: AppColors.destructive),
            child: const Text('Reset'),
          ),
        ],
      ),
    );
    if (confirmed == true) await _run(widget.onReset);
  }

  String get _pairedSummaryLower => _pairedSummary.toLowerCase();

  void _copyDetails() {
    // The exception never carries key material, so it is safe to share.
    Clipboard.setData(
      ClipboardData(
        text:
            'AFK Host identity error (${widget.error.problem.name}): '
            '${widget.error}',
      ),
    );
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(const SnackBar(content: Text('Details copied')));
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(40, 28, 40, 16),
      child: Column(
        children: [
          // The explanation scrolls if text is larger than the compact window;
          // the actions below always stay reachable.
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                children: [
                  const Icon(
                    Icons.warning_amber_rounded,
                    size: 40,
                    color: AppColors.warning,
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'AFK Host can\'t start',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _explanation,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Your phones won\'t be able to connect until this is '
                    'resolved.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.groupedBackground,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _problemSummary,
                          style: const TextStyle(fontSize: 13),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _pairedSummary,
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppColors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (_busy)
            const SizedBox(
              height: 36,
              child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                ElevatedButton(
                  onPressed: () => _run(widget.onRetry),
                  child: const Text('Try Again'),
                ),
                if (_offersReset)
                  OutlinedButton(
                    onPressed: _confirmReset,
                    child: const Text('Reset and Re-pair…'),
                  ),
              ],
            ),
          const SizedBox(height: 6),
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _LinkButton(label: 'Copy Details', onPressed: _copyDetails),
              if (widget.onOpenLog != null) ...[
                const _Dot(),
                _LinkButton(label: 'Open Log', onPressed: widget.onOpenLog!),
              ],
              const _Dot(),
              _LinkButton(label: 'Quit', onPressed: widget.onQuit),
            ],
          ),
        ],
      ),
    );
  }
}

class _LinkButton extends StatelessWidget {
  const _LinkButton({required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onPressed,
      child: Text(
        label,
        style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
      ),
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot();

  @override
  Widget build(BuildContext context) {
    return const Text(
      '·',
      style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
    );
  }
}
