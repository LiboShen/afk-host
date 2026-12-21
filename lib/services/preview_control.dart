/// Handles `preview_*` messages from one phone on the `data` channel.
///
/// `preview_open` adds an entry to the shared [PreviewRegistry] and replies
/// with it; `preview_close` removes one; `preview_list` replies with the
/// list. Every change to the list is pushed to the phone unsolicited, as
/// `terminal_list` is.
library;

import 'dart:async';
import 'dart:convert';

import 'package:afk_shared/afk_shared.dart';

import 'log_service.dart';
import 'preview_registry.dart';

class PreviewControl {
  PreviewControl({
    required this.deviceId,
    required void Function(String message) send,
    PreviewRegistry? registry,
  }) : _send = send,
       _registry = registry ?? PreviewRegistry.shared {
    _registry.addListener(_push);
  }

  final String deviceId;
  final void Function(String message) _send;
  final PreviewRegistry _registry;
  bool _disposed = false;

  /// Returns true if [json] was a preview message.
  bool handle(Map<String, dynamic> json) {
    final type = json[kFieldType];
    if (type is! String || !type.startsWith('preview_')) return false;
    final data = json[kFieldData] is Map<String, dynamic>
        ? json[kFieldData] as Map<String, dynamic>
        : const <String, dynamic>{};
    final reqId = data[kFieldReqId] is int ? data[kFieldReqId] as int : null;
    switch (type) {
      case kPreviewOpen:
        unawaited(_open(reqId, data));
      case kPreviewClose:
        final id = data['id'];
        if (id is String) _registry.close(id);
      case kPreviewList:
        _reply(kPreviewList, reqId, _listData());
      default:
        hlog('[$deviceId] Unknown preview message: $type', source: 'Preview');
    }
    return true;
  }

  /// Sends the current list, for example when the phone's channel opens.
  void sendList() => _reply(kPreviewList, null, _listData());

  void dispose() {
    _disposed = true;
    _registry.removeListener(_push);
  }

  Future<void> _open(int? reqId, Map<String, dynamic> data) async {
    final target = data['target'];
    final sid = data['sid'] is int ? data['sid'] as int : null;
    if (target is! String || target.length > 4096) {
      _reply(kPreviewOpen, reqId, {
        'ok': false,
        'error': kPreviewErrorUnsupported,
        'message': 'Invalid link',
      });
      return;
    }
    try {
      final entry = await _registry.open(target, sid: sid);
      hlog(
        '[$deviceId] Preview ${entry.id}: ${entry.title}',
        source: 'Preview',
      );
      _reply(kPreviewOpen, reqId, {'ok': true, 'entry': entry.toJson()});
    } on PreviewOpenException catch (e) {
      _reply(kPreviewOpen, reqId, {
        'ok': false,
        'error': e.code,
        'message': e.message,
      });
    } catch (e) {
      hlog('[$deviceId] Preview open failed: $e', source: 'Preview');
      _reply(kPreviewOpen, reqId, {
        'ok': false,
        'error': kPreviewErrorNotFound,
        'message': 'Cannot open this link',
      });
    }
  }

  Map<String, dynamic> _listData() => {
    'entries': [for (final e in _registry.entries) e.toJson()],
  };

  void _push() => sendList();

  void _reply(String type, int? reqId, Map<String, dynamic> data) {
    if (_disposed) return;
    _send(
      jsonEncode({
        kFieldType: type,
        'timestamp': DateTime.now().millisecondsSinceEpoch / 1000.0,
        kFieldData: {kFieldReqId: ?reqId, ...data},
      }),
    );
  }
}
