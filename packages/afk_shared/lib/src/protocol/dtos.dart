/// Shared DTOs for AFK remote desktop protocol.
///
/// Single source of truth for data transfer objects exchanged over the
/// data channel. Both client and host use these definitions so serialization
/// is guaranteed consistent.
///
/// Each DTO offers two parse paths:
/// - `fromMap` for the host's platform channel boundary (native code output,
///   bounds already normalized)
/// - `fromJson` for the wire path, which additionally rejects legacy
///   pixel-coordinate bounds sent by pre-normalization hosts
library;

/// Represents a window on the host system.
class WindowInfo {
  /// Unique window identifier (CGWindowID on macOS, HWND on Windows).
  final String id;

  /// Window title.
  final String title;

  /// Application name that owns this window.
  final String appName;

  /// SHA256 hash of the app icon PNG data (for client-side caching).
  final String? iconHash;

  /// Whether this window is on the display currently being streamed.
  final bool isOnStreamingDisplay;

  /// Normalized bounds (0-1) relative to the streaming display.
  /// Null when the host did not report bounds, or when the received bounds
  /// were legacy absolute pixel coordinates (rejected on the wire path).
  final WindowBounds? bounds;

  const WindowInfo({
    required this.id,
    required this.title,
    required this.appName,
    this.iconHash,
    this.isOnStreamingDisplay = true,
    this.bounds,
  });

  /// Parse from a platform channel map (host side).
  ///
  /// No legacy-bounds guard: the host's native layer owns normalization.
  factory WindowInfo.fromMap(Map<dynamic, dynamic> map) {
    return _parse(Map<String, dynamic>.from(map), guardLegacyBounds: false);
  }

  /// Parse from a wire JSON map (client side).
  ///
  /// Bounds that look like absolute pixel coordinates are rejected to avoid
  /// zooming off-screen against pre-normalization hosts.
  factory WindowInfo.fromJson(Map<String, dynamic> json) {
    return _parse(json, guardLegacyBounds: true);
  }

  static WindowInfo _parse(
    Map<String, dynamic> json, {
    required bool guardLegacyBounds,
  }) {
    final rawBounds = json['bounds'];
    WindowBounds? bounds;
    if (rawBounds is Map) {
      final parsed = WindowBounds.fromJson(
        Map<String, dynamic>.from(rawBounds),
      );
      // Legacy hosts send absolute pixel coordinates (e.g. width=1200),
      // which must be ignored. Normalized bounds can slightly exceed 1.0
      // for off-screen windows but never approach pixel magnitudes.
      final looksLikePixels = parsed.width > 2.0 || parsed.height > 2.0;
      if (!(guardLegacyBounds && looksLikePixels)) {
        bounds = parsed;
      }
    }

    return WindowInfo(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      appName: json['appName']?.toString() ?? '',
      iconHash: json['iconHash']?.toString(),
      isOnStreamingDisplay: json['isOnStreamingDisplay'] as bool? ?? true,
      bounds: bounds,
    );
  }

  /// Serialize for the data channel. [isWatched] is added by the caller
  /// based on watch state.
  Map<String, dynamic> toJson({bool isWatched = false}) {
    return {
      'id': id,
      'title': title,
      'appName': appName,
      'isOnStreamingDisplay': isOnStreamingDisplay,
      if (bounds != null) 'bounds': bounds!.toJson(),
      'isWatched': isWatched,
      if (iconHash != null) 'iconHash': iconHash,
    };
  }

  /// Alias for [toJson] (host naming).
  Map<String, dynamic> toMap({bool isWatched = false}) =>
      toJson(isWatched: isWatched);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WindowInfo &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          title == other.title &&
          appName == other.appName &&
          bounds == other.bounds &&
          iconHash == other.iconHash;

  @override
  int get hashCode =>
      id.hashCode ^
      title.hashCode ^
      appName.hashCode ^
      bounds.hashCode ^
      iconHash.hashCode;

  @override
  String toString() => 'WindowInfo(id: $id, title: $title, appName: $appName)';
}

/// Window bounds normalized to 0-1 relative to the streaming display.
class WindowBounds {
  final double x;
  final double y;
  final double width;
  final double height;

  const WindowBounds({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  factory WindowBounds.fromJson(Map<String, dynamic> json) {
    return WindowBounds(
      x: (json['x'] as num?)?.toDouble() ?? 0.0,
      y: (json['y'] as num?)?.toDouble() ?? 0.0,
      width: (json['width'] as num?)?.toDouble() ?? 0.0,
      height: (json['height'] as num?)?.toDouble() ?? 0.0,
    );
  }

  factory WindowBounds.fromMap(Map<dynamic, dynamic> map) {
    return WindowBounds.fromJson(Map<String, dynamic>.from(map));
  }

  Map<String, dynamic> toJson() {
    return {'x': x, 'y': y, 'width': width, 'height': height};
  }

  /// Alias for [toJson] (host naming).
  Map<String, dynamic> toMap() => toJson();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WindowBounds &&
          runtimeType == other.runtimeType &&
          x == other.x &&
          y == other.y &&
          width == other.width &&
          height == other.height;

  @override
  int get hashCode =>
      x.hashCode ^ y.hashCode ^ width.hashCode ^ height.hashCode;
}

/// Icon data with hash for deduplication.
class WindowIconData {
  /// SHA256 hash of the icon PNG data.
  final String hash;

  /// Base64-encoded PNG data.
  final String base64Data;

  const WindowIconData({required this.hash, required this.base64Data});

  factory WindowIconData.fromJson(Map<String, dynamic> json) {
    return WindowIconData(
      hash: json['hash'] as String? ?? '',
      base64Data: json['data'] as String? ?? '',
    );
  }

  factory WindowIconData.fromMap(Map<dynamic, dynamic> map) {
    return WindowIconData.fromJson(Map<String, dynamic>.from(map));
  }

  Map<String, dynamic> toJson() {
    return {'hash': hash, 'data': base64Data};
  }

  /// Alias for [toJson] (host naming).
  Map<String, dynamic> toMap() => toJson();
}

/// A paired device.
class PairedDevice {
  final String deviceId;
  final String publicKey;
  final String? deviceName;
  final DateTime pairedAt;

  PairedDevice({
    required this.deviceId,
    required this.publicKey,
    this.deviceName,
    DateTime? pairedAt,
  }) : pairedAt = pairedAt ?? DateTime.now();

  factory PairedDevice.fromJson(Map<String, dynamic> json) {
    return PairedDevice(
      deviceId: json['deviceId'] as String? ?? '',
      publicKey: json['publicKey'] as String? ?? '',
      deviceName: json['deviceName'] as String?,
      pairedAt: json['pairedAt'] != null
          ? DateTime.parse(json['pairedAt'] as String)
          : null,
    );
  }

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'publicKey': publicKey,
    'deviceName': deviceName,
    'pairedAt': pairedAt.toIso8601String(),
  };
}
