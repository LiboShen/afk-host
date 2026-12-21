/// X11 cursor image capture using Dart FFI with libXfixes.
///
/// Captures cursor images via XFixesGetCursorImage and converts to PNG
/// for sending to remote clients. Pure FFI for performance.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../log_service.dart';

// X11 types
typedef Display = Void;

// XFixesCursorImage structure from X11/extensions/Xfixes.h
final class XFixesCursorImage extends Struct {
  @Int16()
  external int x;

  @Int16()
  external int y;

  @Uint16()
  external int width;

  @Uint16()
  external int height;

  @Uint16()
  external int xhot;

  @Uint16()
  external int yhot;

  // ABI padding aligning cursorSerial to 8 bytes, as in the C struct.
  @Uint32()
  external int _padding; // ignore: unused_field

  @Uint64()
  external int cursorSerial;

  external Pointer<Uint64> pixels;

  @Uint64()
  external int atom;

  external Pointer<Utf8> name;
}

// Native function typedefs
typedef XOpenDisplayNative = Pointer<Display> Function(Pointer<Utf8> name);
typedef XOpenDisplayDart = Pointer<Display> Function(Pointer<Utf8> name);

typedef XCloseDisplayNative = Int32 Function(Pointer<Display> display);
typedef XCloseDisplayDart = int Function(Pointer<Display> display);

typedef XFixesGetCursorImageNative =
    Pointer<XFixesCursorImage> Function(Pointer<Display> display);
typedef XFixesGetCursorImageDart =
    Pointer<XFixesCursorImage> Function(Pointer<Display> display);

typedef XFreeNative = Int32 Function(Pointer<Void> data);
typedef XFreeDart = int Function(Pointer<Void> data);

typedef XFixesQueryExtensionNative =
    Int32 Function(
      Pointer<Display> display,
      Pointer<Int32> eventBase,
      Pointer<Int32> errorBase,
    );
typedef XFixesQueryExtensionDart =
    int Function(
      Pointer<Display> display,
      Pointer<Int32> eventBase,
      Pointer<Int32> errorBase,
    );

typedef XFixesQueryVersionNative =
    Int32 Function(
      Pointer<Display> display,
      Pointer<Int32> major,
      Pointer<Int32> minor,
    );
typedef XFixesQueryVersionDart =
    int Function(
      Pointer<Display> display,
      Pointer<Int32> major,
      Pointer<Int32> minor,
    );

/// Cursor data from X11.
class X11CursorData {
  final String imageData; // Base64 PNG
  final double hotSpotX;
  final double hotSpotY;
  final int width;
  final int height;
  final int hash;

  X11CursorData({
    required this.imageData,
    required this.hotSpotX,
    required this.hotSpotY,
    required this.width,
    required this.height,
    required this.hash,
  });

  Map<String, dynamic> toMap() => {
    'imageData': imageData,
    'hotSpotX': hotSpotX,
    'hotSpotY': hotSpotY,
    'width': width,
    'height': height,
    'hash': hash,
  };
}

/// Callback for cursor changes.
typedef X11CursorCallback = void Function(Map<String, dynamic> cursorData);

/// Monitors X11 cursor changes and captures cursor images.
class X11CursorMonitor {
  static final X11CursorMonitor shared = X11CursorMonitor._();

  X11CursorMonitor._();

  bool _initialized = false;
  bool _isMonitoring = false;
  Timer? _pollTimer;
  int? _lastCursorHash;

  // FFI handles
  DynamicLibrary? _libX11;
  DynamicLibrary? _libXfixes;
  Pointer<Display>? _display;

  // FFI functions
  late XOpenDisplayDart _xOpenDisplay;
  late XCloseDisplayDart _xCloseDisplay;
  late XFixesGetCursorImageDart _xFixesGetCursorImage;
  late XFreeDart _xFree;
  late XFixesQueryExtensionDart _xFixesQueryExtension;
  late XFixesQueryVersionDart _xFixesQueryVersion;

  // Polling interval (50ms for responsive updates)
  static const _pollingInterval = Duration(milliseconds: 50);

  // Callback for cursor changes
  X11CursorCallback? onCursorChanged;

  bool get isInitialized => _initialized;
  bool get isMonitoring => _isMonitoring;

  Future<bool> initialize() async {
    if (_initialized) return true;

    if (!Platform.isLinux) {
      hlog('X11CursorMonitor only works on Linux', source: 'X11Cursor');
      return false;
    }

    final display = Platform.environment['DISPLAY'];
    if (display == null || display.isEmpty) {
      hlog('DISPLAY is not set', source: 'X11Cursor');
      return false;
    }

    try {
      _libX11 = DynamicLibrary.open('libX11.so.6');
      _libXfixes = DynamicLibrary.open('libXfixes.so.3');

      _xOpenDisplay = _libX11!
          .lookupFunction<XOpenDisplayNative, XOpenDisplayDart>('XOpenDisplay');
      _xCloseDisplay = _libX11!
          .lookupFunction<XCloseDisplayNative, XCloseDisplayDart>(
            'XCloseDisplay',
          );
      _xFree = _libX11!.lookupFunction<XFreeNative, XFreeDart>('XFree');
      _xFixesGetCursorImage = _libXfixes!
          .lookupFunction<XFixesGetCursorImageNative, XFixesGetCursorImageDart>(
            'XFixesGetCursorImage',
          );
      _xFixesQueryExtension = _libXfixes!
          .lookupFunction<XFixesQueryExtensionNative, XFixesQueryExtensionDart>(
            'XFixesQueryExtension',
          );
      _xFixesQueryVersion = _libXfixes!
          .lookupFunction<XFixesQueryVersionNative, XFixesQueryVersionDart>(
            'XFixesQueryVersion',
          );

      _display = _xOpenDisplay(Pointer.fromAddress(0));

      if (_display == null || _display == nullptr) {
        hlog('Failed to open X display', source: 'X11Cursor');
        return false;
      }

      // Verify XFixes extension
      final eventBase = calloc<Int32>();
      final errorBase = calloc<Int32>();
      final hasXfixes = _xFixesQueryExtension(_display!, eventBase, errorBase);
      calloc.free(eventBase);
      calloc.free(errorBase);

      if (hasXfixes == 0) {
        hlog('XFixes extension not available', source: 'X11Cursor');
        _cleanup();
        return false;
      }

      // Query version (need 4.0+ for cursor image)
      final majorVersion = calloc<Int32>();
      final minorVersion = calloc<Int32>();
      majorVersion.value = 4;
      minorVersion.value = 0;
      _xFixesQueryVersion(_display!, majorVersion, minorVersion);
      final major = majorVersion.value;
      final minor = minorVersion.value;
      calloc.free(majorVersion);
      calloc.free(minorVersion);

      hlog('XFixes version: $major.$minor', source: 'X11Cursor');

      if (major < 4) {
        hlog('XFixes version too old (need 4.0+)', source: 'X11Cursor');
        _cleanup();
        return false;
      }

      _initialized = true;
      hlog('Initialized on DISPLAY=$display', source: 'X11Cursor');
      return true;
    } catch (e) {
      hlog('Failed to initialize: $e', source: 'X11Cursor');
      _cleanup();
      return false;
    }
  }

  void _cleanup() {
    if (_display != null && _display != nullptr) {
      _xCloseDisplay(_display!);
      _display = null;
    }
    _libX11 = null;
    _libXfixes = null;
    _initialized = false;
  }

  Future<void> startMonitoring() async {
    if (_isMonitoring) return;

    if (!_initialized && !await initialize()) {
      hlog('Failed to initialize', source: 'X11Cursor');
      return;
    }

    _isMonitoring = true;
    _lastCursorHash = null;

    hlog('Started cursor monitoring', source: 'X11Cursor');

    _checkCursorState();
    _pollTimer = Timer.periodic(_pollingInterval, (_) => _checkCursorState());
  }

  void stopMonitoring() {
    if (!_isMonitoring) return;

    hlog('Stopped cursor monitoring', source: 'X11Cursor');

    _pollTimer?.cancel();
    _pollTimer = null;
    _isMonitoring = false;
    _lastCursorHash = null;
  }

  void _checkCursorState() {
    try {
      final cursorData = getCurrentCursorSync();
      if (cursorData == null) return;

      // Only notify if cursor changed
      if (cursorData.hash == _lastCursorHash) return;

      _lastCursorHash = cursorData.hash;
      onCursorChanged?.call(cursorData.toMap());
    } catch (e) {
      hlog('Cursor check error: $e', source: 'X11Cursor');
    }
  }

  X11CursorData? getCurrentCursorSync() {
    if (!_initialized || _display == null) return null;

    Pointer<XFixesCursorImage>? cursorImage;
    try {
      cursorImage = _xFixesGetCursorImage(_display!);

      if (cursorImage == nullptr || cursorImage.address == 0) {
        return null;
      }

      final width = cursorImage.ref.width;
      final height = cursorImage.ref.height;
      final xhot = cursorImage.ref.xhot;
      final yhot = cursorImage.ref.yhot;
      final serial = cursorImage.ref.cursorSerial;
      final pixels = cursorImage.ref.pixels;

      if (width <= 0 || height <= 0 || width > 256 || height > 256) {
        _xFree(cursorImage.cast<Void>());
        return null;
      }

      if (pixels == nullptr || pixels.address == 0) {
        _xFree(cursorImage.cast<Void>());
        return null;
      }

      final pngData = _convertToPng(pixels, width, height);
      _xFree(cursorImage.cast<Void>());

      if (pngData == null) return null;

      return X11CursorData(
        imageData: base64Encode(pngData),
        hotSpotX: xhot.toDouble(),
        hotSpotY: yhot.toDouble(),
        width: width,
        height: height,
        hash: serial,
      );
    } catch (e, stack) {
      hlog('Failed to get cursor: $e\n$stack', source: 'X11Cursor');
      if (cursorImage != null && cursorImage != nullptr) {
        try {
          _xFree(cursorImage.cast<Void>());
        } catch (_) {}
      }
      return null;
    }
  }

  Future<X11CursorData?> getCurrentCursor() async {
    if (!_initialized && !await initialize()) return null;
    return getCurrentCursorSync();
  }

  Uint8List? _convertToPng(Pointer<Uint64> pixels, int width, int height) {
    if (width <= 0 || height <= 0 || width > 256 || height > 256) {
      return null;
    }

    final rgba = Uint8List(width * height * 4);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final i = y * width + x;
        final argb = pixels[i];
        final a = (argb >> 24) & 0xFF;
        final r = (argb >> 16) & 0xFF;
        final g = (argb >> 8) & 0xFF;
        final b = argb & 0xFF;

        final j = i * 4;
        rgba[j] = r;
        rgba[j + 1] = g;
        rgba[j + 2] = b;
        rgba[j + 3] = a;
      }
    }

    return _createPng(rgba, width, height);
  }

  Uint8List _createPng(Uint8List rgba, int width, int height) {
    final out = BytesBuilder();

    // PNG signature
    out.add([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

    // IHDR chunk
    final ihdr = BytesBuilder();
    ihdr.add(_uint32BE(width));
    ihdr.add(_uint32BE(height));
    ihdr.addByte(8); // bit depth
    ihdr.addByte(6); // color type: RGBA
    ihdr.addByte(0); // compression
    ihdr.addByte(0); // filter
    ihdr.addByte(0); // interlace
    _writeChunk(out, 'IHDR', ihdr.toBytes());

    // IDAT chunk
    final rawData = BytesBuilder();
    for (var y = 0; y < height; y++) {
      rawData.addByte(0); // filter: none
      final rowStart = y * width * 4;
      rawData.add(rgba.sublist(rowStart, rowStart + width * 4));
    }

    final compressed = _deflateUncompressed(rawData.toBytes());
    _writeChunk(out, 'IDAT', compressed);

    // IEND chunk
    _writeChunk(out, 'IEND', Uint8List(0));

    return out.toBytes();
  }

  void _writeChunk(BytesBuilder out, String type, Uint8List data) {
    out.add(_uint32BE(data.length));
    final typeBytes = Uint8List.fromList(type.codeUnits);
    out.add(typeBytes);
    out.add(data);

    final crcData = BytesBuilder();
    crcData.add(typeBytes);
    crcData.add(data);
    out.add(_uint32BE(_crc32(crcData.toBytes())));
  }

  Uint8List _uint32BE(int value) {
    return Uint8List.fromList([
      (value >> 24) & 0xFF,
      (value >> 16) & 0xFF,
      (value >> 8) & 0xFF,
      value & 0xFF,
    ]);
  }

  Uint8List _deflateUncompressed(Uint8List data) {
    final out = BytesBuilder();

    out.addByte(0x78);
    out.addByte(0x01);

    var offset = 0;
    while (offset < data.length) {
      final remaining = data.length - offset;
      final blockSize = remaining > 65535 ? 65535 : remaining;
      final isLast = offset + blockSize >= data.length;

      out.addByte(isLast ? 0x01 : 0x00);
      out.addByte(blockSize & 0xFF);
      out.addByte((blockSize >> 8) & 0xFF);
      out.addByte((~blockSize) & 0xFF);
      out.addByte(((~blockSize) >> 8) & 0xFF);
      out.add(data.sublist(offset, offset + blockSize));

      offset += blockSize;
    }

    out.add(_uint32BE(_adler32(data)));

    return out.toBytes();
  }

  int _adler32(Uint8List data) {
    var a = 1;
    var b = 0;
    for (final byte in data) {
      a = (a + byte) % 65521;
      b = (b + a) % 65521;
    }
    return (b << 16) | a;
  }

  static final _crc32Table = _generateCrc32Table();

  static List<int> _generateCrc32Table() {
    final table = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      var c = i;
      for (var j = 0; j < 8; j++) {
        c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      table[i] = c;
    }
    return table;
  }

  int _crc32(Uint8List data) {
    var crc = 0xFFFFFFFF;
    for (final byte in data) {
      crc = _crc32Table[(crc ^ byte) & 0xFF] ^ (crc >> 8);
    }
    return crc ^ 0xFFFFFFFF;
  }
}
