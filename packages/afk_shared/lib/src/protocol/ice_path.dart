/// Works out which path a WebRTC connection ended up on, direct or through a
/// TURN relay, from the entries of a `getStats()` report.
library;

/// The path a connected peer is using.
enum IcePathKind { direct, relayed, unknown }

/// One `getStats()` entry: its id, type and values, as flutter_webrtc and
/// libwebrtc report them.
typedef IceStatsEntry = ({
  String id,
  String type,
  Map<dynamic, dynamic> values,
});

/// The selected candidate pair's path, and a short description for logs,
/// such as `relayed (relay/udp ↔ srflx/udp)`.
///
/// The selected pair is the one the transport names in
/// `selectedCandidatePairId`; failing that, a succeeded pair marked
/// `selected` or `nominated`. The path is relayed when either end of that
/// pair is a `relay` candidate.
({IcePathKind kind, String description}) describeIcePath(
  Iterable<IceStatsEntry> entries,
) {
  final byId = {for (final entry in entries) entry.id: entry};
  IceStatsEntry? pair;
  for (final entry in byId.values) {
    if (entry.type != 'transport') continue;
    final id = entry.values['selectedCandidatePairId'];
    if (id is String && byId[id]?.type == 'candidate-pair') {
      pair = byId[id];
      break;
    }
  }
  pair ??= byId.values
      .where(
        (e) =>
            e.type == 'candidate-pair' &&
            e.values['state'] == 'succeeded' &&
            (e.values['selected'] == true || e.values['nominated'] == true),
      )
      .firstOrNull;
  if (pair == null) return (kind: IcePathKind.unknown, description: 'unknown');

  String side(String key) {
    final candidate = byId[pair!.values[key]];
    final type = candidate?.values['candidateType'];
    final protocol =
        candidate?.values['relayProtocol'] ?? candidate?.values['protocol'];
    return type is String ? '$type/${protocol ?? '?'}' : '?';
  }

  final local = side('localCandidateId');
  final remote = side('remoteCandidateId');
  if (local == '?' && remote == '?') {
    return (kind: IcePathKind.unknown, description: 'unknown');
  }
  final relayed = local.startsWith('relay/') || remote.startsWith('relay/');
  final kind = relayed ? IcePathKind.relayed : IcePathKind.direct;
  return (kind: kind, description: '${kind.name} ($local ↔ $remote)');
}
