/// Settings for AFK Host, shown as a destination inside the main window.
///
/// Sections are switched by a horizontal strip rather than a rail of their
/// own: the window already has a sidebar, and a second navigation column
/// would not fit beside it at the terminal's minimum width.
/// Pairing is inline within the General section.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import '../theme/app_theme.dart';
import 'pressable.dart';
import '../services/auto_update_service.dart';
import '../services/device_storage.dart';
import '../services/display_wake_service.dart';
import '../services/host_lifecycle.dart';
import '../services/launch_at_login_service.dart';
import '../services/log_service.dart';
import '../services/pairing_service.dart';

class SettingsView extends StatefulWidget {
  final PairingService pairingService;
  final VoidCallback onPairingSuccess;

  const SettingsView({
    super.key,
    required this.pairingService,
    required this.onPairingSuccess,
  });

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  int _selectedIndex = 0;
  final _sections = const ['General', 'Support', 'About'];

  @override
  Widget build(BuildContext context) {
    // Own Material surface: this now renders inside the window shell's black
    // terminal background rather than the app's Scaffold.
    return Material(
      color: AppColors.background,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SectionTabs(
            sections: _sections,
            selectedIndex: _selectedIndex,
            onSelect: (i) => setState(() => _selectedIndex = i),
          ),
          // Settings is prose and forms, so it stops widening well before the
          // terminal does. Cap it and centre it rather than stretching rows
          // across a full-screen window.
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: _buildContent(),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildContent() {
    switch (_selectedIndex) {
      case 0:
        return _GeneralSection(
          pairingService: widget.pairingService,
          onPairingSuccess: widget.onPairingSuccess,
        );
      case 1:
        return const _SupportSection();
      case 2:
        return const _AboutSection();
      default:
        return const SizedBox.shrink();
    }
  }
}

// ─────────────────────────────────────────────────────────────
// Section tabs
// ─────────────────────────────────────────────────────────────

class _SectionTabs extends StatelessWidget {
  final List<String> sections;
  final int selectedIndex;
  final ValueChanged<int> onSelect;

  const _SectionTabs({
    required this.sections,
    required this.selectedIndex,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: AppColors.separator)),
      ),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
      // Section labels plus the sidebar can overrun the window's minimum
      // width, so the strip scrolls instead of clipping a section out of reach.
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (var i = 0; i < sections.length; i++)
              _SectionTab(
                label: sections[i],
                icon: _iconFor(i),
                isSelected: i == selectedIndex,
                onTap: () => onSelect(i),
              ),
          ],
        ),
      ),
    );
  }

  IconData _iconFor(int index) {
    switch (index) {
      case 0:
        return Icons.devices;
      case 1:
        return Icons.build_outlined;
      case 2:
        return Icons.info_outline;
      default:
        return Icons.circle;
    }
  }
}

class _SectionTab extends StatefulWidget {
  final String label;
  final IconData icon;
  final bool isSelected;
  final VoidCallback onTap;

  const _SectionTab({
    required this.label,
    required this.icon,
    required this.isSelected,
    required this.onTap,
  });

  @override
  State<_SectionTab> createState() => _SectionTabState();
}

class _SectionTabState extends State<_SectionTab> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.isSelected;
    return Semantics(
      selected: selected,
      child: Pressable(
        onPressed: widget.onTap,
        semanticLabel: widget.label,
        onHoverChanged: (value) => setState(() => _hovered = value),
        onFocusChanged: (value) => setState(() => _focused = value),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          margin: const EdgeInsets.only(right: 2),
          decoration: BoxDecoration(
            color: selected
                ? AppColors.accent.withValues(alpha: 0.15)
                : (_hovered ? AppColors.separator : null),
            border: Border.all(
              color: _focused ? AppColors.accent : Colors.transparent,
            ),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              Icon(
                widget.icon,
                size: 14,
                color: selected ? AppColors.accent : AppColors.textSecondary,
              ),
              const SizedBox(width: 6),
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 13,
                  // Weight and fill both carry selection, never colour alone.
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected
                      ? AppColors.textPrimary
                      : AppColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// General Section
// ─────────────────────────────────────────────────────────────

class _GeneralSection extends StatefulWidget {
  final PairingService pairingService;
  final VoidCallback onPairingSuccess;

  const _GeneralSection({
    required this.pairingService,
    required this.onPairingSuccess,
  });

  @override
  State<_GeneralSection> createState() => _GeneralSectionState();
}

class _GeneralSectionState extends State<_GeneralSection> {
  bool _isPairing = false;
  PairingState _pairingState = PairingState.idle;
  StreamSubscription<PairingState>? _subscription;
  bool _launchAtLoginSupported = false;
  bool _launchAtLogin = false;
  bool _responsiveStreaming = false;
  bool _audioStreaming = false;
  bool _closeNotice = true;

  @override
  void initState() {
    super.initState();
    _loadLaunchAtLoginState();
    _loadStreamQuality();
    _loadAudioStreaming();
    DeviceStorage.shared.audioStreamingEnabled.addListener(_loadAudioStreaming);
    _loadCloseNotice();
  }

  Future<void> _loadLaunchAtLoginState() async {
    final supported = await LaunchAtLoginService.shared.isSupported();
    final enabled = supported
        ? await LaunchAtLoginService.shared.isEnabled()
        : false;
    if (mounted) {
      setState(() {
        _launchAtLoginSupported = supported;
        _launchAtLogin = enabled;
      });
    }
  }

  Future<void> _setLaunchAtLogin(bool enabled) async {
    final success = await LaunchAtLoginService.shared.setEnabled(enabled);
    if (success && mounted) {
      setState(() => _launchAtLogin = enabled);
    }
  }

  void _loadStreamQuality() {
    setState(() {
      _responsiveStreaming = DeviceStorage.shared.isResponsiveStreaming;
    });
  }

  Future<void> _setStreamQuality(bool responsive) async {
    await DeviceStorage.shared.setStreamQuality(responsive ? 2.0 : 1.0);
    setState(() => _responsiveStreaming = responsive);
  }

  void _loadAudioStreaming() {
    if (!mounted) return;
    setState(() {
      _audioStreaming = DeviceStorage.shared.audioStreamingEnabled.value;
    });
  }

  Future<void> _setAudioStreaming(bool enabled) async {
    try {
      await DeviceStorage.shared.setAudioStreamingEnabled(enabled);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Could not save the system audio preference. Try again.',
          ),
        ),
      );
    }
  }

  /// Stored as suppression, shown as the reminder itself, so the switch reads
  /// the way the dialog's checkbox does: on means AFK still explains.
  void _loadCloseNotice() {
    setState(() {
      _closeNotice = !DeviceStorage.shared.isTerminalCloseNoticeSuppressed;
    });
  }

  Future<void> _setCloseNotice(bool enabled) async {
    await DeviceStorage.shared.setTerminalCloseNoticeSuppressed(!enabled);
    setState(() => _closeNotice = enabled);
  }

  Future<void> _setPreventAutoLock(bool enabled) async {
    try {
      await DeviceStorage.shared.setPreventAutoLockEnabled(enabled);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Could not save the automatic locking preference. Try again.',
          ),
        ),
      );
    }
  }

  @override
  void dispose() {
    DeviceStorage.shared.audioStreamingEnabled.removeListener(
      _loadAudioStreaming,
    );
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final clients = DeviceStorage.shared.getPairedClients();

    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      children: [
        // Startup section (only shown if supported)
        if (_launchAtLoginSupported) ...[
          _SectionHeader(title: 'Startup'),
          const SizedBox(height: 8),
          _Card(
            children: [
              _CardRow(
                label: 'Launch at Login',
                trailing: Transform.scale(
                  scale: 0.7,
                  child: Switch.adaptive(
                    value: _launchAtLogin,
                    onChanged: _setLaunchAtLogin,
                    activeTrackColor: AppColors.accent,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
        ],
        if (DisplayWakeService.shared.supportsAutoLockPrevention) ...[
          _SectionHeader(title: 'Connection'),
          const SizedBox(height: 8),
          _Card(
            children: [
              _CardRow(
                label: 'Prevent Automatic Locking',
                trailing: ValueListenableBuilder<bool>(
                  valueListenable: DeviceStorage.shared.preventAutoLockEnabled,
                  builder: (context, enabled, child) => Transform.scale(
                    scale: 0.7,
                    child: Switch.adaptive(
                      value: enabled,
                      onChanged: _setPreventAutoLock,
                      activeTrackColor: AppColors.accent,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              'Prevents automatic locking while a client is connected, including '
              'terminal-only connections. Leaves your Mac exposed to anyone '
              'nearby. Manual locks still work.',
              style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
            ),
          ),
          const SizedBox(height: 24),
        ],
        // Terminal section. Offered wherever closing the window detaches a
        // viewer rather than ending anything, since that is what the reminder
        // explains — and where there is no notice there is nothing to reverse.
        if (closingHidesWindow()) ...[
          _SectionHeader(title: 'Terminal'),
          const SizedBox(height: 8),
          _Card(
            children: [
              _CardRow(
                label: 'Remind Me When Closing',
                trailing: Transform.scale(
                  scale: 0.7,
                  child: Switch.adaptive(
                    value: _closeNotice,
                    onChanged: _setCloseNotice,
                    activeTrackColor: AppColors.accent,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: const Text(
              'Closing the AFK window keeps your terminal sessions running. '
              'AFK explains this before hiding the window, until you choose '
              '“Don’t show this again”.',
              style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
            ),
          ),
          const SizedBox(height: 24),
        ],
        // Streaming section
        _SectionHeader(title: 'Streaming'),
        const SizedBox(height: 8),
        _Card(
          children: [
            _CardRow(
              label: 'Responsive Mode',
              trailing: Transform.scale(
                scale: 0.7,
                child: Switch.adaptive(
                  value: _responsiveStreaming,
                  onChanged: _setStreamQuality,
                  activeTrackColor: AppColors.accent,
                ),
              ),
            ),
            _CardRow(
              label: 'Stream System Audio',
              trailing: Transform.scale(
                scale: 0.7,
                child: Switch.adaptive(
                  value: _audioStreaming,
                  onChanged: DeviceStorage.shared.isAudioStreamingManaged
                      ? null
                      : _setAudioStreaming,
                  activeTrackColor: AppColors.accent,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            _responsiveStreaming
                ? 'Streams at half resolution for faster response. Recommended for Retina displays.'
                : 'Full resolution for maximum sharpness. May be slower on some connections.',
            style: const TextStyle(
              fontSize: 11,
              color: AppColors.textSecondary,
            ),
          ),
        ),
        const SizedBox(height: 4),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            DeviceStorage.shared.isAudioStreamingManaged
                ? 'System audio is managed by AFK_AUDIO_STREAMING.'
                : 'System audio plays on the client '
                      '${Platform.isMacOS ? '(macOS 13+). Changes apply immediately.' : '(via PulseAudio). Enabling may require reconnecting; disabling applies immediately.'}',
            style: const TextStyle(
              fontSize: 11,
              color: AppColors.textSecondary,
            ),
          ),
        ),
        const SizedBox(height: 24),
        // Paired Devices section
        _SectionHeader(title: 'Paired Devices'),
        const SizedBox(height: 8),
        _Card(
          children: [
            // Status row
            _CardRow(
              label: 'Status',
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _StatusDot(isActive: clients.isNotEmpty),
                  const SizedBox(width: 6),
                  Text(
                    clients.isNotEmpty
                        ? '${clients.length} device${clients.length == 1 ? '' : 's'} paired'
                        : 'Not Paired',
                    style: const TextStyle(
                      fontSize: 13,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            // Device list
            for (final client in clients) ...[
              const _CardDivider(),
              _DeviceRow(
                name: client.deviceName ?? 'iOS Device',
                date: client.pairedAt,
                onRemove: () => _removeDevice(client),
              ),
            ],
            // Pair button or pairing UI
            const _CardDivider(),
            if (_isPairing)
              _PairingContent(
                state: _pairingState,
                code: widget.pairingService.currentCode ?? '',
                error: widget.pairingService.errorMessage,
                onCancel: _cancelPairing,
                onRetry: _startPairing,
              )
            else
              _CardRow(
                onTap: _startPairing,
                child: const Text(
                  'Pair New Device...',
                  style: TextStyle(fontSize: 13, color: AppColors.accent),
                ),
              ),
          ],
        ),
      ],
    );
  }

  void _startPairing() {
    setState(() {
      _isPairing = true;
      _pairingState = PairingState.generating;
    });

    _subscription?.cancel();
    _subscription = widget.pairingService.startPairing().listen((state) {
      setState(() => _pairingState = state);

      if (state == PairingState.success) {
        widget.onPairingSuccess();
        // Auto-close pairing after short delay
        Future.delayed(const Duration(seconds: 1), () {
          if (mounted) {
            setState(() => _isPairing = false);
            widget.pairingService.reset();
          }
        });
      }
    });
  }

  void _cancelPairing() {
    _subscription?.cancel();
    widget.pairingService.cancelPairing();
    setState(() => _isPairing = false);
  }

  void _removeDevice(PairedClient client) async {
    await DeviceStorage.shared.clearPairedClients();
    setState(() {});
  }
}

class _PairingContent extends StatelessWidget {
  final PairingState state;
  final String code;
  final String? error;
  final VoidCallback onCancel;
  final VoidCallback onRetry;

  const _PairingContent({
    required this.state,
    required this.code,
    required this.error,
    required this.onCancel,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Column(
        children: [
          _buildContent(),
          const SizedBox(height: 16),
          _buildActions(),
        ],
      ),
    );
  }

  Widget _buildContent() {
    switch (state) {
      case PairingState.idle:
      case PairingState.generating:
        return const Column(
          children: [
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: AppColors.textSecondary,
              ),
            ),
            SizedBox(height: 12),
            Text(
              'Generating code...',
              style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
            ),
          ],
        );

      case PairingState.waitingForClient:
        final first = code.length >= 3 ? code.substring(0, 3) : code;
        final second = code.length >= 6 ? code.substring(3, 6) : '';
        return Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              decoration: BoxDecoration(
                color: AppColors.background,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    first,
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 2,
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: Text(
                      '–',
                      style: TextStyle(
                        fontSize: 28,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                  Text(
                    second,
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 2,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Enter this code on your iPhone',
              style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
            ),
          ],
        );

      case PairingState.success:
        return const Column(
          children: [
            Icon(Icons.check_circle, size: 32, color: AppColors.success),
            SizedBox(height: 8),
            Text(
              'Paired!',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
            ),
          ],
        );

      case PairingState.error:
      case PairingState.timeout:
        return Column(
          children: [
            Icon(
              state == PairingState.timeout
                  ? Icons.schedule
                  : Icons.warning_amber_rounded,
              size: 32,
              color: state == PairingState.timeout
                  ? AppColors.textSecondary
                  : AppColors.warning,
            ),
            const SizedBox(height: 8),
            Text(
              state == PairingState.timeout ? 'Timed out' : (error ?? 'Failed'),
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.textSecondary,
              ),
            ),
          ],
        );
    }
  }

  Widget _buildActions() {
    switch (state) {
      case PairingState.idle:
      case PairingState.generating:
      case PairingState.waitingForClient:
        return TextButton(onPressed: onCancel, child: const Text('Cancel'));
      case PairingState.success:
        return const SizedBox.shrink();
      case PairingState.error:
      case PairingState.timeout:
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            TextButton(onPressed: onCancel, child: const Text('Cancel')),
            const SizedBox(width: 8),
            ElevatedButton(onPressed: onRetry, child: const Text('Retry')),
          ],
        );
    }
  }
}

class _DeviceRow extends StatelessWidget {
  final String name;
  final DateTime date;
  final VoidCallback onRemove;

  const _DeviceRow({
    required this.name,
    required this.date,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: const TextStyle(fontSize: 13)),
                const SizedBox(height: 2),
                Text(
                  'Paired ${_formatDate(date)}',
                  style: const TextStyle(
                    fontSize: 11,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          GestureDetector(
            onTap: onRemove,
            child: const Icon(
              Icons.delete_outline,
              size: 16,
              color: AppColors.destructive,
            ),
          ),
        ],
      ),
    );
  }

  String _formatDate(DateTime date) {
    final months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    return '${months[date.month - 1]} ${date.day}, ${date.year}';
  }
}

// ─────────────────────────────────────────────────────────────
// Support Section
// ─────────────────────────────────────────────────────────────

class _SupportSection extends StatefulWidget {
  const _SupportSection();

  @override
  State<_SupportSection> createState() => _SupportSectionState();
}

class _SupportSectionState extends State<_SupportSection> {
  bool _copied = false;
  int _logSize = 0;

  @override
  void initState() {
    super.initState();
    _refreshLogSize();
  }

  Future<void> _refreshLogSize() async {
    final size = await LogService.shared.getLogSize();
    if (mounted) setState(() => _logSize = size);
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) {
      return '$bytes B';
    } else if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    } else {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      children: [
        _SectionHeader(title: 'Diagnostic Logs'),
        const SizedBox(height: 8),
        _Card(
          children: [
            _CardRow(
              label: 'Log Size',
              trailing: Text(
                _formatBytes(_logSize),
                style: const TextStyle(
                  fontSize: 13,
                  color: AppColors.textSecondary,
                ),
              ),
            ),
            const _CardDivider(),
            _CardRow(
              child: Row(
                children: [
                  OutlinedButton(
                    onPressed: _copyLogs,
                    child: Text(_copied ? 'Copied!' : 'Copy Logs'),
                  ),
                  const SizedBox(width: 8),
                  TextButton(onPressed: _clearLogs, child: const Text('Clear')),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        const Text(
          'Copy logs to share with the developer for troubleshooting.',
          style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
        ),

        const SizedBox(height: 28),

        // Feedback
        _SectionHeader(title: 'Feedback'),
        const SizedBox(height: 8),
        _Card(
          children: [
            _CardRow(
              onTap: () => launchUrl(
                Uri.parse('https://app.youform.com/forms/t3xgvtxk'),
              ),
              child: const Row(
                children: [
                  Icon(
                    Icons.feedback_outlined,
                    size: 16,
                    color: AppColors.accent,
                  ),
                  SizedBox(width: 8),
                  Text(
                    'Send Feedback',
                    style: TextStyle(fontSize: 13, color: AppColors.accent),
                  ),
                  Spacer(),
                  Icon(
                    Icons.open_in_new,
                    size: 14,
                    color: AppColors.textSecondary,
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            'Report bugs, request features, or share your thoughts.',
            style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
          ),
        ),
      ],
    );
  }

  Future<void> _copyLogs() async {
    await LogService.shared.copyToClipboard();
    setState(() => _copied = true);
    Future.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _clearLogs() async {
    await LogService.shared.clearLogs();
    await Future.delayed(const Duration(milliseconds: 500));
    _refreshLogSize();
  }
}

// ─────────────────────────────────────────────────────────────
// About Section
// ─────────────────────────────────────────────────────────────

class _AboutSection extends StatefulWidget {
  const _AboutSection();

  @override
  State<_AboutSection> createState() => _AboutSectionState();
}

class _AboutSectionState extends State<_AboutSection> {
  bool _checking = false;
  String _version = '';

  @override
  void initState() {
    super.initState();
    _loadVersion();
  }

  Future<void> _loadVersion() async {
    final info = await PackageInfo.fromPlatform();
    if (mounted) {
      setState(
        () => _version = 'Version ${info.version} (${info.buildNumber})',
      );
    }
  }

  Future<void> _checkForUpdates() async {
    setState(() => _checking = true);
    await AutoUpdateService.shared.checkForUpdates();
    // Small delay to show feedback
    await Future.delayed(const Duration(milliseconds: 500));
    if (mounted) setState(() => _checking = false);
  }

  @override
  Widget build(BuildContext context) {
    final showUpdateButton = AutoUpdateService.shared.isSupported;

    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // App icon
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: Image.asset('assets/app_icon.png', width: 64, height: 64),
          ),
          const SizedBox(height: 16),
          const Text(
            'AFK Host',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          Text(
            _version,
            style: const TextStyle(
              fontSize: 11,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'Remote desktop for mobile',
            style: TextStyle(fontSize: 11, color: AppColors.textSecondary),
          ),
          const SizedBox(height: 20),
          if (showUpdateButton)
            OutlinedButton(
              onPressed: _checking ? null : _checkForUpdates,
              child: _checking
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Check for Updates...'),
            ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────
// Shared Widgets
// ─────────────────────────────────────────────────────────────

class _SectionHeader extends StatelessWidget {
  final String title;
  const _SectionHeader({required this.title});

  @override
  Widget build(BuildContext context) {
    return Text(
      title.toUpperCase(),
      style: const TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w500,
        color: AppColors.textSecondary,
        letterSpacing: 0.5,
      ),
    );
  }
}

class _Card extends StatelessWidget {
  final List<Widget> children;
  const _Card({required this.children});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.groupedBackground,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(children: children),
    );
  }
}

class _CardRow extends StatelessWidget {
  final String? label;
  final Widget? trailing;
  final Widget? child;
  final VoidCallback? onTap;

  const _CardRow({this.label, this.trailing, this.child, this.onTap});

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child:
          child ??
          Row(
            children: [
              if (label != null)
                Text(label!, style: const TextStyle(fontSize: 13)),
              const Spacer(),
              ?trailing,
            ],
          ),
    );

    if (onTap != null) {
      return GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: content,
      );
    }
    return content;
  }
}

class _CardDivider extends StatelessWidget {
  const _CardDivider();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.only(left: 12),
      child: Divider(height: 1, thickness: 0.5),
    );
  }
}

class _StatusDot extends StatelessWidget {
  final bool isActive;
  const _StatusDot({required this.isActive});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: isActive ? AppColors.success : AppColors.textSecondary,
      ),
    );
  }
}
