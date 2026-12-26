/// Explicit host clipboard access through the native AppKit adapter.
library;

import 'dart:io';

import 'package:afk_shared/afk_shared.dart';
import 'package:flutter/services.dart';

class HostClipboard extends NativeClipboardAdapter {
  const HostClipboard();

  static bool get supported => Platform.isMacOS;
  static const _channel = MethodChannel('app.afkdev/clipboard');

  @override
  Future<Object?> invoke(
    String method, [
    Map<String, Object>? arguments,
  ]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, arguments);
    } on PlatformException catch (e) {
      throw ClipFailure.fromJson({
        if (e.details is Map) ...Map<String, dynamic>.from(e.details as Map),
        'status': e.code,
      });
    }
  }
}
