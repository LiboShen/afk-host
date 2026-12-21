/// Validates ICE server lists sent over signaling and merges them without
/// duplicates.
///
/// Lists arrive from the other device (in `connect` and `webrtc_offer`) and
/// go straight into a WebRTC configuration, so anything that isn't a plain
/// STUN or TURN entry is dropped and the list is kept short.
library;

/// Most ICE server entries accepted from the wire. A phone sends two TURN
/// entries; the host adds STUN and possibly its own TURN server.
const int kMaxIceServerEntries = 6;

const int _maxFieldLength = 512;

final _urlPattern = RegExp(r'^(stun|turn|turns):[^\s]+$');

/// Returns the valid entries of [raw] as fresh maps, or an empty list.
///
/// An entry is valid when `urls` is one URL, or a non-empty list of URLs,
/// each starting with `stun:`, `turn:` or `turns:`. TURN entries must carry
/// a string `username` and `credential`. Other keys are dropped. At most
/// [kMaxIceServerEntries] entries are returned.
List<Map<String, dynamic>> parseIceServers(Object? raw) {
  if (raw is! List) return const [];
  final out = <Map<String, dynamic>>[];
  for (final item in raw) {
    if (out.length >= kMaxIceServerEntries) break;
    if (item is! Map) continue;
    final urls = _urls(item['urls']);
    if (urls == null) continue;
    final entry = <String, dynamic>{
      'urls': urls.length == 1 ? urls.single : urls,
    };
    final needsAuth = urls.any((u) => !u.startsWith('stun:'));
    final username = item['username'];
    final credential = item['credential'];
    if (needsAuth) {
      if (!_validField(username) || !_validField(credential)) continue;
      entry['username'] = username;
      entry['credential'] = credential;
    }
    out.add(entry);
  }
  return out;
}

/// [base] followed by the entries of [extra] whose URLs [base] doesn't
/// already have, capped at [kMaxIceServerEntries].
List<Map<String, dynamic>> mergeIceServers(
  List<Map<String, dynamic>> base,
  List<Map<String, dynamic>> extra,
) {
  final seen = <String>{for (final entry in base) ..._entryUrls(entry)};
  final out = [...base];
  for (final entry in extra) {
    if (out.length >= kMaxIceServerEntries) break;
    final urls = _entryUrls(entry);
    if (urls.every(seen.contains)) continue;
    seen.addAll(urls);
    out.add(entry);
  }
  return out;
}

/// Whether any entry of [servers] is a TURN server.
bool hasTurnServer(List<Map<String, dynamic>> servers) =>
    servers.any((entry) => _entryUrls(entry).any((u) => u.startsWith('turn')));

List<String>? _urls(Object? value) {
  final list = value is String
      ? [value]
      : value is List
      ? value
      : null;
  if (list == null || list.isEmpty || list.length > 8) return null;
  final urls = <String>[];
  for (final url in list) {
    if (url is! String ||
        url.length > _maxFieldLength ||
        !_urlPattern.hasMatch(url)) {
      return null;
    }
    urls.add(url);
  }
  return urls;
}

Iterable<String> _entryUrls(Map<String, dynamic> entry) {
  final urls = entry['urls'];
  if (urls is String) return [urls];
  if (urls is List) return urls.whereType<String>();
  return const [];
}

bool _validField(Object? value) =>
    value is String && value.isNotEmpty && value.length <= _maxFieldLength;
