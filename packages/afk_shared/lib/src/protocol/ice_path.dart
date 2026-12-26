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

/// The selected candidate pair's path, current RTT in milliseconds (if
/// reported), and a description such as `relayed (relay/tls ↔ srflx/udp)`.
///
/// If the transport doesn't identify a pair, use a unique succeeded pair
/// marked `selected` or, failing that, `nominated`. Either end can be a relay.
({
  IcePathKind kind,
  String description,
  double? rttMs,
  String? localRelayProtocol,
})
describeIcePath(
  Iterable<IceStatsEntry> entries, {
  String? remoteRelayProtocol,
}) {
  final byId = {for (final entry in entries) entry.id: entry};
  final pair = _selectedPair(byId);
  final seconds = pair?.values['currentRoundTripTime'];
  final rttMs = seconds is num && seconds.isFinite && seconds >= 0
      ? seconds.toDouble() * 1000
      : null;

  // Only the relay's owner knows its TURN transport. The candidate's UDP
  // protocol can describe the relay-to-peer leg even on TURN/TLS.
  String? localRelayProtocol;
  String side(String key) {
    final candidate = byId[pair?.values[key]];
    final type = candidate?.values['candidateType'];
    if (type == 'relay') {
      final local = key == 'localCandidateId';
      final protocol =
          candidate?.values['relayProtocol'] ??
          (local ? null : remoteRelayProtocol);
      if (protocol == 'udp' || protocol == 'tcp' || protocol == 'tls') {
        if (local) localRelayProtocol = protocol as String;
        return 'relay/$protocol';
      }
      return 'relay/?';
    }
    return type is String
        ? '$type/${candidate?.values['protocol'] ?? '?'}'
        : '?';
  }

  final local = side('localCandidateId');
  final remote = side('remoteCandidateId');
  if (local == '?' && remote == '?') {
    return (
      kind: IcePathKind.unknown,
      description: 'unknown',
      rttMs: rttMs,
      localRelayProtocol: null,
    );
  }
  final relayed = local.startsWith('relay/') || remote.startsWith('relay/');
  final kind = relayed ? IcePathKind.relayed : IcePathKind.direct;
  return (
    kind: kind,
    description: '${kind.name} ($local ↔ $remote)',
    rttMs: rttMs,
    localRelayProtocol: localRelayProtocol,
  );
}

IceStatsEntry? _selectedPair(Map<String, IceStatsEntry> byId) {
  for (final entry in byId.values) {
    if (entry.type != 'transport') continue;
    final id = entry.values['selectedCandidatePairId'];
    if (id is String && byId[id]?.type == 'candidate-pair') return byId[id];
  }

  // Old nominations can survive a path change. Never break ties by report order.
  final succeeded = byId.values.where(
    (e) => e.type == 'candidate-pair' && e.values['state'] == 'succeeded',
  );
  final selected = succeeded.where((e) => e.values['selected'] == true);
  if (selected.isNotEmpty) return selected.singleOrNull;
  return succeeded.where((e) => e.values['nominated'] == true).singleOrNull;
}
