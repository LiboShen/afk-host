/// X11-specific window manager using xdotool and xprop.
///
/// Provides window enumeration, focus, and manipulation for X11 sessions.
/// This enables feature parity with macOS and Windows for window management.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:image/image.dart' as img;

import '../../models/window_info.dart';
import '../log_service.dart';

/// Window information from X11.
class X11Window {
  final String id;
  final String title;
  final String appName;
  final int x;
  final int y;
  final int width;
  final int height;
  final int pid;

  X11Window({
    required this.id,
    required this.title,
    required this.appName,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.pid,
  });
}

/// Cached icon data for an application.
class X11IconData {
  final String hash;
  final String base64Data;

  X11IconData({required this.hash, required this.base64Data});
}

class X11WindowManager {
  static final X11WindowManager shared = X11WindowManager._();

  X11WindowManager._();

  bool _initialized = false;
  int _screenWidth = 0;
  int _screenHeight = 0;

  /// Icon cache by app name (all windows of same app share icon).
  final Map<String, X11IconData?> _iconCache = {};

  /// Cache of failed icon lookups to avoid repeated attempts.
  final Set<String> _iconLookupFailed = {};

  bool get isInitialized => _initialized;

  Future<bool> initialize() async {
    if (_initialized) return true;

    if (!Platform.isLinux) {
      hlog('X11WindowManager only works on Linux', source: 'X11Window');
      return false;
    }

    final display = Platform.environment['DISPLAY'];
    if (display == null || display.isEmpty) {
      hlog(
        'DISPLAY is not set, cannot use X11 window management',
        source: 'X11Window',
      );
      return false;
    }

    final xdotoolOk = await _commandExists('xdotool');
    if (!xdotoolOk) {
      hlog('xdotool not found in PATH', source: 'X11Window');
      return false;
    }

    final gotGeometry = await _refreshDisplayGeometry();
    if (!gotGeometry) {
      hlog('Failed to get display geometry', source: 'X11Window');
      return false;
    }

    _initialized = true;
    hlog(
      'Initialized on DISPLAY=$display (${_screenWidth}x$_screenHeight)',
      source: 'X11Window',
    );
    return true;
  }

  Future<bool> _commandExists(String command) async {
    try {
      final result = await Process.run('which', [command]);
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _refreshDisplayGeometry() async {
    try {
      final result = await Process.run('xdotool', ['getdisplaygeometry']);
      if (result.exitCode != 0) return false;

      final text = (result.stdout as String).trim();
      final parts = text.split(RegExp(r'\s+'));
      if (parts.length >= 2) {
        final width = int.tryParse(parts[0]);
        final height = int.tryParse(parts[1]);
        if (width != null && height != null && width > 0 && height > 0) {
          _screenWidth = width;
          _screenHeight = height;
          return true;
        }
      }
      return false;
    } catch (e) {
      hlog('Failed to query display geometry: $e', source: 'X11Window');
      return false;
    }
  }

  /// Get display dimensions.
  (int, int) get displaySize => (_screenWidth, _screenHeight);

  /// Get all visible windows using wmctrl (single process, much faster).
  Future<List<X11Window>> getWindows() async {
    if (!_initialized && !await initialize()) return [];

    try {
      // wmctrl -lGp returns all window info in one command:
      // window_id  desktop  pid  x  y  width  height  hostname  title
      final result = await Process.run('wmctrl', ['-lGp']);

      if (result.exitCode != 0) {
        // Fallback to old method if wmctrl fails
        return _getWindowsLegacy();
      }

      final lines = (result.stdout as String).trim().split('\n');
      final windows = <X11Window>[];

      for (final line in lines) {
        if (line.isEmpty) continue;

        // Parse: 0x01000003  0  1234  50  50  1920  1080  hostname  Window Title Here
        // Fields are space-separated, but title can contain spaces
        final parts = line.split(RegExp(r'\s+'));
        if (parts.length < 9) continue;

        final windowId = parts[0];
        final pid = int.tryParse(parts[2]) ?? 0;
        final x = int.tryParse(parts[3]) ?? 0;
        final y = int.tryParse(parts[4]) ?? 0;
        final width = int.tryParse(parts[5]) ?? 0;
        final height = int.tryParse(parts[6]) ?? 0;
        // parts[7] is hostname, title is everything after
        final title = parts.sublist(8).join(' ');

        // Skip tiny windows (likely hidden/decorations)
        if (width < 50 || height < 50) continue;
        if (title.isEmpty) continue;

        // Get app name from PID
        final appName = pid > 0 ? await _getAppNameFromPid(pid) : 'Unknown';

        windows.add(
          X11Window(
            id: windowId,
            title: title,
            appName: appName,
            x: x,
            y: y,
            width: width,
            height: height,
            pid: pid,
          ),
        );
      }

      return windows;
    } catch (e) {
      hlog('Failed to get windows: $e', source: 'X11Window');
      return [];
    }
  }

  /// Legacy method using xdotool (slower, fallback).
  Future<List<X11Window>> _getWindowsLegacy() async {
    try {
      final searchResult = await Process.run('xdotool', [
        'search',
        '--onlyvisible',
        '--name',
        '',
      ]);

      if (searchResult.exitCode != 0) return [];

      final windowIds = (searchResult.stdout as String)
          .trim()
          .split('\n')
          .where((id) => id.isNotEmpty)
          .toList();

      final windows = <X11Window>[];
      for (final windowId in windowIds) {
        final window = await _getWindowInfo(windowId);
        if (window != null) {
          windows.add(window);
        }
      }
      return windows;
    } catch (e) {
      return [];
    }
  }

  /// Get information about a specific window.
  Future<X11Window?> _getWindowInfo(String windowId) async {
    try {
      // Get window name
      final nameResult = await Process.run('xdotool', [
        'getwindowname',
        windowId,
      ]);
      if (nameResult.exitCode != 0) return null;
      final title = (nameResult.stdout as String).trim();

      // Skip windows with empty titles
      if (title.isEmpty) return null;

      // Get window geometry
      final geoResult = await Process.run('xdotool', [
        'getwindowgeometry',
        '--shell',
        windowId,
      ]);
      if (geoResult.exitCode != 0) return null;

      final geoLines = (geoResult.stdout as String).trim().split('\n');
      int x = 0, y = 0, width = 0, height = 0;

      for (final line in geoLines) {
        final parts = line.split('=');
        if (parts.length != 2) continue;
        final key = parts[0].trim();
        final value = int.tryParse(parts[1].trim()) ?? 0;

        switch (key) {
          case 'X':
            x = value;
          case 'Y':
            y = value;
          case 'WIDTH':
            width = value;
          case 'HEIGHT':
            height = value;
        }
      }

      // Skip tiny windows (likely hidden/decorations)
      if (width < 50 || height < 50) return null;

      // Get window PID
      int pid = 0;
      final pidResult = await Process.run('xdotool', [
        'getwindowpid',
        windowId,
      ]);
      if (pidResult.exitCode == 0) {
        pid = int.tryParse((pidResult.stdout as String).trim()) ?? 0;
      }

      // Get app name from PID
      String appName = 'Unknown';
      if (pid > 0) {
        appName = await _getAppNameFromPid(pid);
      }

      return X11Window(
        id: windowId,
        title: title,
        appName: appName,
        x: x,
        y: y,
        width: width,
        height: height,
        pid: pid,
      );
    } catch (e) {
      hlog('Failed to get window info for $windowId: $e', source: 'X11Window');
      return null;
    }
  }

  /// Get application name from PID.
  Future<String> _getAppNameFromPid(int pid) async {
    try {
      // Try to read /proc/[pid]/comm for the process name
      final commFile = File('/proc/$pid/comm');
      if (await commFile.exists()) {
        final name = (await commFile.readAsString()).trim();
        if (name.isNotEmpty) return name;
      }

      // Fallback: try /proc/[pid]/cmdline
      final cmdlineFile = File('/proc/$pid/cmdline');
      if (await cmdlineFile.exists()) {
        final cmdline = await cmdlineFile.readAsString();
        // cmdline is null-separated; get first part and extract basename
        final cmd = cmdline.split('\x00').first;
        final basename = cmd.split('/').last;
        if (basename.isNotEmpty) return basename;
      }
    } catch (_) {
      // Ignore errors
    }
    return 'Unknown';
  }

  /// Get the currently focused window ID (returns hex format to match wmctrl).
  Future<String?> getActiveWindow() async {
    if (!_initialized && !await initialize()) return null;

    try {
      final result = await Process.run('xdotool', ['getactivewindow']);
      if (result.exitCode != 0) return null;

      final windowIdStr = (result.stdout as String).trim();
      if (windowIdStr.isEmpty) return null;

      // xdotool returns decimal, convert to hex to match wmctrl format
      final windowIdInt = int.tryParse(windowIdStr);
      if (windowIdInt == null) return windowIdStr;

      return '0x${windowIdInt.toRadixString(16).padLeft(8, '0')}';
    } catch (e) {
      hlog('Failed to get active window: $e', source: 'X11Window');
      return null;
    }
  }

  /// Focus/activate a window by ID (accepts hex format from wmctrl).
  Future<bool> focusWindow(String windowId) async {
    if (!_initialized && !await initialize()) return false;

    try {
      // Convert hex to decimal if needed (xdotool expects decimal)
      final decimalId = _hexToDecimal(windowId);

      // Use windowactivate which also brings the window to front
      final result = await Process.run('xdotool', [
        'windowactivate',
        '--sync',
        decimalId,
      ]);
      return result.exitCode == 0;
    } catch (e) {
      hlog('Failed to focus window $windowId: $e', source: 'X11Window');
      return false;
    }
  }

  /// Convert hex window ID (0x...) to decimal string for xdotool.
  String _hexToDecimal(String windowId) {
    if (windowId.startsWith('0x')) {
      final parsed = int.tryParse(windowId.substring(2), radix: 16);
      if (parsed != null) return parsed.toString();
    }
    return windowId; // Already decimal or unknown format
  }

  /// Move a window to a specific position (absolute pixels).
  Future<bool> moveWindow(String windowId, int x, int y) async {
    if (!_initialized && !await initialize()) return false;

    try {
      final decimalId = _hexToDecimal(windowId);
      final result = await Process.run('xdotool', [
        'windowmove',
        decimalId,
        '$x',
        '$y',
      ]);
      return result.exitCode == 0;
    } catch (e) {
      hlog('Failed to move window $windowId: $e', source: 'X11Window');
      return false;
    }
  }

  /// Resize a window (absolute pixels).
  Future<bool> resizeWindow(String windowId, int width, int height) async {
    if (!_initialized && !await initialize()) return false;

    try {
      final decimalId = _hexToDecimal(windowId);
      final result = await Process.run('xdotool', [
        'windowsize',
        decimalId,
        '$width',
        '$height',
      ]);
      return result.exitCode == 0;
    } catch (e) {
      hlog('Failed to resize window $windowId: $e', source: 'X11Window');
      return false;
    }
  }

  /// Set window bounds using normalized coordinates (0-1).
  Future<bool> setWindowBounds({
    required String windowId,
    required double normX,
    required double normY,
    required double normWidth,
    required double normHeight,
  }) async {
    if (!_initialized && !await initialize()) return false;

    // Convert normalized to pixel coordinates
    final x = (normX * _screenWidth).round();
    final y = (normY * _screenHeight).round();
    final width = (normWidth * _screenWidth).round();
    final height = (normHeight * _screenHeight).round();

    // Move and resize
    final moveOk = await moveWindow(windowId, x, y);
    final resizeOk = await resizeWindow(windowId, width, height);

    return moveOk && resizeOk;
  }

  // ============ Icon Extraction ============

  /// Get icon for a window. Returns hash and base64 PNG data.
  /// Uses caching by app name since all windows of same app share the icon.
  Future<X11IconData?> getWindowIcon(
    String windowId,
    String appName,
    int pid,
  ) async {
    // Check cache first
    if (_iconCache.containsKey(appName)) {
      return _iconCache[appName];
    }

    // Check if we already failed to get this icon
    if (_iconLookupFailed.contains(appName)) {
      return null;
    }

    // Try _NET_WM_ICON first (most direct)
    var icon = await _getNetWmIcon(windowId);

    // Fallback to desktop file lookup
    if (icon == null && pid > 0) {
      icon = await _getIconFromDesktopFile(appName, pid);
    }

    if (icon != null) {
      _iconCache[appName] = icon;
    } else {
      _iconLookupFailed.add(appName);
    }

    return icon;
  }

  /// Get icon hash for a window (for WindowInfo).
  Future<String?> _getIconHash(String windowId, String appName, int pid) async {
    final icon = await getWindowIcon(windowId, appName, pid);
    return icon?.hash;
  }

  /// Get icon data by hash (for icon_request handling).
  X11IconData? getIconByHash(String hash) {
    for (final icon in _iconCache.values) {
      if (icon != null && icon.hash == hash) {
        return icon;
      }
    }
    return null;
  }

  /// Extract icon from _NET_WM_ICON window property.
  Future<X11IconData?> _getNetWmIcon(String windowId) async {
    try {
      // xprop outputs: _NET_WM_ICON(CARDINAL) = width, height, pixel1, pixel2, ...
      final result = await Process.run('xprop', [
        '-id',
        windowId,
        '-notype',
        '_NET_WM_ICON',
      ]);

      if (result.exitCode != 0) return null;

      final output = (result.stdout as String).trim();
      if (output.isEmpty || output.contains('not found')) return null;

      // Parse the output: "_NET_WM_ICON = 32, 32, 123456, 789012, ..."
      final equalsIndex = output.indexOf('=');
      if (equalsIndex == -1) return null;

      final dataStr = output.substring(equalsIndex + 1).trim();
      if (dataStr.isEmpty) return null;

      // Parse comma-separated integers
      final values = <int>[];
      for (final part in dataStr.split(',')) {
        final trimmed = part.trim();
        if (trimmed.isEmpty) continue;
        final value = int.tryParse(trimmed);
        if (value == null) break; // Stop on parse error
        values.add(value);
      }

      if (values.length < 3) {
        return null; // Need at least width, height, 1 pixel
      }

      // Find the best icon size (prefer 32x32, accept 16-128)
      int offset = 0;
      int bestWidth = 0;
      int bestHeight = 0;
      int bestOffset = -1;

      while (offset + 2 < values.length) {
        final width = values[offset];
        final height = values[offset + 1];
        final pixelCount = width * height;

        if (width <= 0 ||
            height <= 0 ||
            offset + 2 + pixelCount > values.length) {
          break; // Invalid or truncated data
        }

        // Prefer 32x32, but accept sizes between 16 and 128
        if (width >= 16 && width <= 128 && height >= 16 && height <= 128) {
          // Prefer sizes closer to 32
          final currentDiff = (bestWidth - 32).abs() + (bestHeight - 32).abs();
          final newDiff = (width - 32).abs() + (height - 32).abs();

          if (bestOffset == -1 || newDiff < currentDiff) {
            bestWidth = width;
            bestHeight = height;
            bestOffset = offset;
          }
        }

        offset += 2 + pixelCount;
      }

      if (bestOffset == -1) return null;

      // Extract the icon pixels
      final width = bestWidth;
      final height = bestHeight;
      final pixelStart = bestOffset + 2;
      final pixelCount = width * height;

      if (pixelStart + pixelCount > values.length) return null;

      // Create RGBA image (X11 uses ARGB, we need to convert)
      final image = img.Image(width: width, height: height);

      for (var i = 0; i < pixelCount; i++) {
        final argb = values[pixelStart + i];
        final a = (argb >> 24) & 0xFF;
        final r = (argb >> 16) & 0xFF;
        final g = (argb >> 8) & 0xFF;
        final b = argb & 0xFF;

        final x = i % width;
        final y = i ~/ width;
        image.setPixelRgba(x, y, r, g, b, a);
      }

      // Resize to 32x32 if needed
      final resized = (width != 32 || height != 32)
          ? img.copyResize(
              image,
              width: 32,
              height: 32,
              interpolation: img.Interpolation.linear,
            )
          : image;

      // Encode to PNG
      final pngData = Uint8List.fromList(img.encodePng(resized));

      // Compute SHA256 hash
      final hash = sha256.convert(pngData).toString();
      final base64Data = base64Encode(pngData);

      return X11IconData(hash: hash, base64Data: base64Data);
    } catch (e) {
      hlog('Failed to get _NET_WM_ICON for $windowId: $e', source: 'X11Icon');
      return null;
    }
  }

  /// Get icon from .desktop file lookup.
  Future<X11IconData?> _getIconFromDesktopFile(String appName, int pid) async {
    try {
      // Get the executable path and name from /proc
      String? execName;
      String? execPath;
      final commFile = File('/proc/$pid/comm');
      if (await commFile.exists()) {
        execName = (await commFile.readAsString()).trim().toLowerCase();
      }

      // Try to get the executable path for bundled icon lookup
      final exeLink = Link('/proc/$pid/exe');
      if (await exeLink.exists()) {
        try {
          execPath = await exeLink.target();
        } catch (_) {
          // Ignore permission errors
        }
      }

      if (execName == null || execName.isEmpty) return null;

      // First, try bundled icon in app's data directory
      if (execPath != null) {
        final bundledIcon = await _getBundledIcon(execPath);
        if (bundledIcon != null) return bundledIcon;
      }

      // Search for .desktop file
      final desktopDirs = [
        '${Platform.environment['HOME']}/.local/share/applications',
        '/usr/share/applications',
        '/usr/local/share/applications',
        '/var/lib/flatpak/exports/share/applications',
        '${Platform.environment['HOME']}/.local/share/flatpak/exports/share/applications',
      ];

      String? iconName;

      for (final dir in desktopDirs) {
        final dirEntity = Directory(dir);
        if (!await dirEntity.exists()) continue;

        await for (final entity in dirEntity.list()) {
          if (entity is! File || !entity.path.endsWith('.desktop')) continue;

          try {
            final content = await entity.readAsString();

            // Check if this .desktop file matches our app
            // Look for Exec= line containing our exec name
            final execMatch = RegExp(
              r'^Exec=(.+)$',
              multiLine: true,
            ).firstMatch(content);
            if (execMatch == null) continue;

            final execLine = execMatch.group(1)!.toLowerCase();
            final execBasename = execLine.split('/').last.split(' ').first;

            // Match by exec name or app name
            if (execBasename != execName &&
                !execBasename.contains(execName) &&
                !entity.path.toLowerCase().contains(execName)) {
              continue;
            }

            // Found matching .desktop file, extract Icon=
            final iconMatch = RegExp(
              r'^Icon=(.+)$',
              multiLine: true,
            ).firstMatch(content);
            if (iconMatch != null) {
              iconName = iconMatch.group(1)!.trim();
              break;
            }
          } catch (_) {
            continue;
          }
        }

        if (iconName != null) break;
      }

      if (iconName == null) return null;

      // Resolve icon path
      final iconPath = await _resolveIconPath(iconName);
      if (iconPath == null) return null;

      // Read and convert icon
      return await _loadIconFromFile(iconPath);
    } catch (e) {
      hlog(
        'Failed to get icon from .desktop for $appName: $e',
        source: 'X11Icon',
      );
      return null;
    }
  }

  /// Try to get icon bundled with the application (Flutter apps).
  Future<X11IconData?> _getBundledIcon(String execPath) async {
    try {
      final execDir = File(execPath).parent.path;

      // Common bundled icon locations for Flutter Linux apps
      final possiblePaths = [
        '$execDir/data/app_icon.png',
        '$execDir/data/icon.png',
        '$execDir/../share/icons/hicolor/256x256/apps/app_icon.png',
        '$execDir/../share/pixmaps/app_icon.png',
      ];

      for (final path in possiblePaths) {
        final file = File(path);
        if (await file.exists()) {
          return await _loadIconFromFile(path);
        }
      }
    } catch (e) {
      hlog('Failed to get bundled icon: $e', source: 'X11Icon');
    }
    return null;
  }

  /// Resolve icon name to file path using icon theme.
  Future<String?> _resolveIconPath(String iconName) async {
    // If it's already an absolute path, use it directly
    if (iconName.startsWith('/')) {
      if (await File(iconName).exists()) return iconName;
      return null;
    }

    // Search in icon theme directories
    final iconDirs = [
      '/usr/share/icons/hicolor',
      '/usr/share/pixmaps',
      '${Platform.environment['HOME']}/.local/share/icons/hicolor',
      '/usr/share/icons/Adwaita', // GNOME default
      '/usr/share/icons/breeze', // KDE default
    ];

    final sizes = [
      '32x32',
      '48x48',
      '64x64',
      '128x128',
      '24x24',
      '16x16',
      'scalable',
    ];
    final categories = ['apps', 'applications'];
    final extensions = ['png', 'svg', 'xpm'];

    // Try themed icons first
    for (final iconDir in iconDirs) {
      for (final size in sizes) {
        for (final category in categories) {
          for (final ext in extensions) {
            final path = '$iconDir/$size/$category/$iconName.$ext';
            if (await File(path).exists()) return path;
          }
        }
      }
    }

    // Try pixmaps directory
    for (final ext in extensions) {
      final path = '/usr/share/pixmaps/$iconName.$ext';
      if (await File(path).exists()) return path;
    }

    return null;
  }

  /// Load icon from file and convert to PNG.
  Future<X11IconData?> _loadIconFromFile(String path) async {
    try {
      img.Image? image;

      if (path.endsWith('.svg')) {
        image = await _loadSvgIcon(path);
      } else if (path.endsWith('.xpm')) {
        // XPM is complex, skip for now
        hlog('XPM icons not supported: $path', source: 'X11Icon');
        return null;
      } else {
        // Try to decode as PNG/JPG/etc.
        final file = File(path);
        final bytes = await file.readAsBytes();
        image = img.decodeImage(bytes);
      }

      if (image == null) return null;

      // Resize to 32x32
      final resized = (image.width != 32 || image.height != 32)
          ? img.copyResize(
              image,
              width: 32,
              height: 32,
              interpolation: img.Interpolation.linear,
            )
          : image;

      // Encode to PNG
      final pngData = Uint8List.fromList(img.encodePng(resized));

      // Compute SHA256 hash
      final hash = sha256.convert(pngData).toString();
      final base64Data = base64Encode(pngData);

      return X11IconData(hash: hash, base64Data: base64Data);
    } catch (e) {
      hlog('Failed to load icon from $path: $e', source: 'X11Icon');
      return null;
    }
  }

  /// Load SVG icon using rsvg-convert.
  Future<img.Image?> _loadSvgIcon(String path) async {
    try {
      // Use rsvg-convert to render SVG to PNG (part of librsvg)
      final result = await Process.run('rsvg-convert', [
        '-w',
        '32',
        '-h',
        '32',
        '-f',
        'png',
        path,
      ]);

      if (result.exitCode != 0) {
        // rsvg-convert not available or failed
        hlog(
          'rsvg-convert failed for $path (install librsvg2-bin for SVG support)',
          source: 'X11Icon',
        );
        return null;
      }

      // stdout contains the PNG data
      final pngBytes = result.stdout as List<int>;
      if (pngBytes.isEmpty) return null;

      return img.decodePng(Uint8List.fromList(pngBytes));
    } catch (e) {
      hlog('Failed to load SVG icon $path: $e', source: 'X11Icon');
      return null;
    }
  }

  /// Clear icon cache (useful when app list changes significantly).
  void clearIconCache() {
    _iconCache.clear();
    _iconLookupFailed.clear();
  }

  // ============ Window Info Conversion ============

  /// Convert X11 windows to WindowInfo list for the service layer.
  Future<({List<WindowInfo> windows, String? focusedWindowId})>
  getWindowsAsWindowInfo() async {
    final x11Windows = await getWindows();
    final focusedId = await getActiveWindow();

    // Refresh display geometry in case it changed
    await _refreshDisplayGeometry();

    // Build WindowInfo list with icons
    final windows = <WindowInfo>[];

    for (final w in x11Windows) {
      // Normalize bounds to 0-1
      final bounds = WindowBounds(
        x: _screenWidth > 0 ? w.x / _screenWidth : 0.0,
        y: _screenHeight > 0 ? w.y / _screenHeight : 0.0,
        width: _screenWidth > 0 ? w.width / _screenWidth : 0.0,
        height: _screenHeight > 0 ? w.height / _screenHeight : 0.0,
      );

      // Get icon hash (uses cache, so fast for repeated calls)
      final iconHash = await _getIconHash(w.id, w.appName, w.pid);

      windows.add(
        WindowInfo(
          id: w.id,
          title: w.title,
          appName: w.appName,
          bounds: bounds,
          iconHash: iconHash,
          isOnStreamingDisplay: true, // X11 single-display assumption for now
        ),
      );
    }

    return (windows: windows, focusedWindowId: focusedId);
  }
}
