/// Collapsible navigation spine for the host window.
///
/// Renders every session the [TerminalSessionManager] owns as a selectable
/// row — display title, cwd, ready-for-input status, active treatment, and a
/// passive glyph when a paired device holds the session — plus New and End
/// Session affordances,
/// and pins Settings as a peer destination in the footer. Purely a viewer:
/// it reads the manager and reports intent through callbacks, so session
/// lifecycle stays in the manager and the pane stays responsible for focus.
library;

import 'package:afk_shared/afk_shared.dart' show kTerminalHolderHost;
import 'package:flutter/material.dart';

import '../services/terminal_session_manager.dart';
import '../theme/app_theme.dart';
import 'pressable.dart';
import 'terminal_shortcuts.dart';

/// Width of the expanded sidebar. Fits a two-line row without crowding the
/// terminal on a laptop-width window.
const double kTerminalSidebarWidth = 200;

/// Width of the collapsed rail. Holds only the expand button, so the toggle
/// stays visible and keyboard-reachable in a window that has no toolbar.
const double kTerminalSidebarRailWidth = 36;

class TerminalSidebar extends StatelessWidget {
  final TerminalSessionManager manager;
  final bool collapsed;
  final VoidCallback onToggleCollapsed;
  final VoidCallback onNewSession;
  final ValueChanged<String> onSelectSession;
  final ValueChanged<String> onEndSession;

  /// Resolves a session's holder id to a friendly device name. Supplied by
  /// the screen so this list stays a pure view of the manager.
  final String Function(String holder) holderLabel;

  /// Shows Settings in the main pane. Null where the window has no Settings
  /// destination to offer, which also hides the footer entirely.
  final VoidCallback? onOpenSettings;

  /// Whether Settings, rather than a session, is the current destination.
  final bool settingsSelected;

  const TerminalSidebar({
    super.key,
    required this.manager,
    required this.collapsed,
    required this.onToggleCollapsed,
    required this.onNewSession,
    required this.onSelectSession,
    required this.onEndSession,
    required this.holderLabel,
    this.onOpenSettings,
    this.settingsSelected = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: collapsed ? kTerminalSidebarRailWidth : kTerminalSidebarWidth,
      decoration: const BoxDecoration(
        border: Border(right: BorderSide(color: AppColors.separator)),
      ),
      // Own Material surface so the panel carries its own text and icon
      // defaults rather than inheriting the terminal's.
      child: Material(
        color: AppColors.background,
        child: collapsed ? _buildRail() : _buildPanel(),
      ),
    );
  }

  Widget _buildRail() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        const SizedBox(height: 6),
        _toggleButton(),
        if (onOpenSettings != null) ...[
          const Spacer(),
          _settingsButton(),
          const SizedBox(height: 6),
        ],
      ],
    );
  }

  Widget _buildPanel() {
    final sessions = manager.sessions;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            itemCount: sessions.length,
            itemBuilder: (context, index) {
              final session = sessions[index];
              return _SessionRow(
                title: manager.displayTitleFor(session.id),
                cwd: session.displayCwd,
                holderLabel: session.holder == kTerminalHolderHost
                    ? null
                    : holderLabel(session.holder),
                active:
                    !settingsSelected && session.id == manager.activeSessionId,
                waiting: session.hasWaitingNotification,
                onSelect: () => onSelectSession(session.id),
                onEnd: () => onEndSession(session.id),
              );
            },
          ),
        ),
        if (onOpenSettings != null) _buildFooter(),
      ],
    );
  }

  /// Settings sits below the session list, separated from it: it is a peer
  /// destination, not another terminal. Selecting it deselects every session
  /// row, so the sidebar always shows exactly where you are.
  Widget _buildFooter() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Divider(height: 1, thickness: 1, color: AppColors.separator),
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 4, 6, 6),
          child: _DestinationRow(
            icon: Icons.settings_outlined,
            label: 'Settings',
            tooltip: 'Settings ($openSettingsHint)',
            selected: settingsSelected,
            onSelect: onOpenSettings!,
          ),
        ),
      ],
    );
  }

  Widget _settingsButton() {
    return _SidebarIconButton(
      icon: Icons.settings_outlined,
      tooltip: 'Settings ($openSettingsHint)',
      semanticLabel: 'Settings',
      selected: settingsSelected,
      onPressed: onOpenSettings!,
    );
  }

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
      child: Row(
        children: [
          const Expanded(
            child: Text(
              'Terminals',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.6,
                color: AppColors.textSecondary,
              ),
            ),
          ),
          _SidebarIconButton(
            icon: Icons.add,
            tooltip: 'New Terminal ($newTerminalHint)',
            semanticLabel: 'New Terminal',
            onPressed: onNewSession,
          ),
          _toggleButton(),
        ],
      ),
    );
  }

  Widget _toggleButton() {
    final label = collapsed ? 'Show Sidebar' : 'Hide Sidebar';
    return _SidebarIconButton(
      icon: collapsed
          ? Icons.view_sidebar_outlined
          : Icons.view_sidebar_rounded,
      tooltip: '$label ($toggleSidebarHint)',
      semanticLabel: label,
      onPressed: onToggleCollapsed,
    );
  }
}

/// Selection reads as a steady fill; hover is a fainter one. Both are instant,
/// the way a native sidebar behaves. Shared so sessions and destinations speak
/// one visual language.
Color? _rowFill({required bool selected, required bool hovered}) {
  if (selected) return AppColors.accent.withValues(alpha: 0.18);
  if (hovered) return AppColors.separator.withValues(alpha: 0.6);
  return null;
}

/// A destination that is not a session. Carries the session row's selection
/// language and leading-icon alignment, but none of its session affordances.
class _DestinationRow extends StatefulWidget {
  final IconData icon;
  final String label;
  final String tooltip;
  final bool selected;
  final VoidCallback onSelect;

  const _DestinationRow({
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.selected,
    required this.onSelect,
  });

  @override
  State<_DestinationRow> createState() => _DestinationRowState();
}

class _DestinationRowState extends State<_DestinationRow> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: widget.selected,
      container: true,
      child: Tooltip(
        message: widget.tooltip,
        waitDuration: const Duration(milliseconds: 600),
        child: Pressable(
          onPressed: widget.onSelect,
          onHoverChanged: (value) => setState(() => _hovered = value),
          onFocusChanged: (value) => setState(() => _focused = value),
          child: Container(
            padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
            decoration: BoxDecoration(
              color: _rowFill(selected: widget.selected, hovered: _hovered),
              border: Border.all(
                color: _focused ? AppColors.accent : Colors.transparent,
              ),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(
              children: [
                // Same 14pt leading slot session rows use for turn status,
                // so labels line up down the whole sidebar.
                SizedBox(
                  width: 14,
                  child: Icon(
                    widget.icon,
                    size: 13,
                    color: widget.selected
                        ? AppColors.accent
                        : AppColors.textSecondary,
                  ),
                ),
                Expanded(
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.3,
                      // Weight, fill, and the semantic flag all carry
                      // selection — never color on its own.
                      fontWeight: widget.selected
                          ? FontWeight.w600
                          : FontWeight.w400,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One session in the list: title over cwd, with the waiting dot, selection
/// treatment, remote-holder glyph, and an `End Session…` overflow menu.
class _SessionRow extends StatefulWidget {
  final String title;
  final String? cwd;
  final String? holderLabel;
  final bool active;
  final bool waiting;
  final VoidCallback onSelect;
  final VoidCallback onEnd;

  const _SessionRow({
    required this.title,
    required this.cwd,
    required this.holderLabel,
    required this.active,
    required this.waiting,
    required this.onSelect,
    required this.onEnd,
  });

  @override
  State<_SessionRow> createState() => _SessionRowState();
}

class _SessionRowState extends State<_SessionRow> {
  bool _hovered = false;
  bool _focused = false;
  bool _menuOpen = false;

  @override
  Widget build(BuildContext context) {
    final held = widget.holderLabel != null;
    // The overflow button is always present and always live — a control that
    // is invisible but still hittable is worse than a quiet one. It sits back
    // at rest and comes forward under the pointer, on focus, or while open.
    final emphasizeActions = _hovered || _focused || _menuOpen;

    return Semantics(
      selected: widget.active,
      value: widget.waiting ? 'Waiting for input' : null,
      container: true,
      child: Tooltip(
        message: [
          widget.title,
          if (widget.cwd != null) widget.cwd!,
          if (held) 'In use on ${widget.holderLabel}',
          if (widget.waiting) 'Waiting for input',
        ].join('\n'),
        waitDuration: const Duration(milliseconds: 600),
        child: Pressable(
          onPressed: widget.onSelect,
          onHoverChanged: (value) => setState(() => _hovered = value),
          onFocusChanged: (value) => setState(() => _focused = value),
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 1),
            padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
            decoration: BoxDecoration(
              color: _rowFill(selected: widget.active, hovered: _hovered),
              border: Border.all(
                color: _focused ? AppColors.accent : Colors.transparent,
              ),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // The dot means only “waiting for input”. Selection remains
                // visible through fill, title weight, focus, and semantics.
                SizedBox(
                  width: 14,
                  child: widget.waiting
                      ? const Padding(
                          padding: EdgeInsets.only(top: 5),
                          child: Icon(
                            Icons.circle,
                            size: 6,
                            color: AppColors.accent,
                            semanticLabel: 'Waiting for input',
                          ),
                        )
                      : null,
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.3,
                                fontWeight: widget.active
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: AppColors.textPrimary,
                              ),
                            ),
                          ),
                          if (held) ...[
                            const SizedBox(width: 4),
                            Icon(
                              Icons.smartphone,
                              size: 12,
                              color: AppColors.textSecondary,
                              semanticLabel: 'In use on ${widget.holderLabel}',
                            ),
                          ],
                        ],
                      ),
                      if (widget.cwd != null)
                        Text(
                          widget.cwd!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            height: 1.3,
                            color: AppColors.textSecondary,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 2),
                Opacity(
                  opacity: emphasizeActions ? 1 : 0.45,
                  child: MenuAnchor(
                    onOpen: () => setState(() => _menuOpen = true),
                    onClose: () => setState(() => _menuOpen = false),
                    menuChildren: [
                      MenuItemButton(
                        onPressed: widget.onEnd,
                        child: const Text('End Session…'),
                      ),
                    ],
                    builder: (context, controller, _) => _SidebarIconButton(
                      icon: Icons.more_horiz,
                      size: 22,
                      tooltip: 'Actions for ${widget.title}',
                      semanticLabel: 'Actions for ${widget.title}',
                      onPressed: () => controller.isOpen
                          ? controller.close()
                          : controller.open(),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact icon button with a tooltip and semantic label, sized for the
/// sidebar's density rather than Material's default 48pt target.
class _SidebarIconButton extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final String semanticLabel;
  final VoidCallback onPressed;
  final double size;

  /// Set where the button stands in for a destination, so the collapsed rail
  /// can still show which one you are on.
  final bool selected;

  const _SidebarIconButton({
    required this.icon,
    required this.tooltip,
    required this.semanticLabel,
    required this.onPressed,
    this.size = 26,
    this.selected = false,
  });

  @override
  State<_SidebarIconButton> createState() => _SidebarIconButtonState();
}

class _SidebarIconButtonState extends State<_SidebarIconButton> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: widget.selected ? true : null,
      child: Tooltip(
        message: widget.tooltip,
        child: Pressable(
          onPressed: widget.onPressed,
          semanticLabel: widget.semanticLabel,
          onHoverChanged: (value) => setState(() => _hovered = value),
          onFocusChanged: (value) => setState(() => _focused = value),
          child: Container(
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              // Icon buttons keep their own solid hover fill; only the
              // selected treatment is borrowed from the rows.
              color: widget.selected
                  ? AppColors.accent.withValues(alpha: 0.18)
                  : (_hovered ? AppColors.separator : null),
              border: Border.all(
                color: _focused ? AppColors.accent : Colors.transparent,
              ),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Icon(
              widget.icon,
              size: widget.size * 0.62,
              color: widget.selected
                  ? AppColors.accent
                  : AppColors.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}
