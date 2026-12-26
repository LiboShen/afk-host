/// Opt-in data channel diagnostics: probe IDs, byte rates and queue peaks.
library;

import 'ice_path.dart';

// Only after a matching data pong advertises diagnostics may the phone send
// this ID as a text message on terminal. Binary messages always belong to PTYs.
final _diagnosticId = RegExp(r'^afk-rtt:[0-9]{1,20}$');
bool isDiagnosticProbe(String id) =>
    id.length <= 28 && _diagnosticId.hasMatch(id);

const diagnosticChannels = ['input', 'terminal', 'data', 'tunnel'];
typedef ChannelRates = ({int tx, int rx, int peak});

Map<String, List<int>> encodeChannelRates(Map<String, ChannelRates> rates) => {
  for (final entry in rates.entries)
    entry.key: [entry.value.tx, entry.value.rx, entry.value.peak],
};

/// Read only known labels and numeric fields; never log arbitrary peer text.
Map<String, ChannelRates> decodeChannelRates(Object? value) {
  if (value is! Map) return {};
  return {
    for (final label in diagnosticChannels)
      if (value[label] case [
        int tx,
        int rx,
        int peak,
      ] when tx >= 0 && rx >= 0 && peak >= 0)
        label: (tx: tx, rx: rx, peak: peak),
  };
}

/// Native data-channel counters include chunk envelopes and probes. Keep the
/// highest observed queue over the run, so a screenshot retains short spikes.
class ChannelMeter {
  final _baseline = <String, ({int tx, int rx, int us})>{};
  final _peaks = <String, int>{};

  void observe(String? label, int bytes) {
    if (label != null && bytes > (_peaks[label] ?? 0)) _peaks[label] = bytes;
  }

  // The synchronous Flutter getter is only the last event's cached value.
  Future<void> poll(String? label, Future<int> Function() read) async {
    try {
      observe(label, await read());
    } catch (_) {
      // Closing channels and some native backends have no readable counter.
    }
  }

  Map<String, ChannelRates> sample(Iterable<IceStatsEntry> reports, int nowUs) {
    final rates = <String, ChannelRates>{};
    for (final report in reports) {
      if (report.type != 'data-channel') continue;
      final values = report.values;
      final label = values['label'];
      final tx = values['bytesSent'];
      final rx = values['bytesReceived'];
      if (label is! String ||
          !diagnosticChannels.contains(label) ||
          tx is! num ||
          rx is! num ||
          values['state'] == 'closed') {
        continue;
      }
      final prev = _baseline[report.id];
      _baseline[report.id] = (tx: tx.toInt(), rx: rx.toInt(), us: nowUs);
      if (prev == null || nowUs <= prev.us || tx < prev.tx || rx < prev.rx) {
        continue;
      }
      final scale = Duration.microsecondsPerSecond / (nowUs - prev.us);
      rates[label] = (
        tx: ((tx - prev.tx) * scale).round(),
        rx: ((rx - prev.rx) * scale).round(),
        peak: _peaks[label] ?? 0,
      );
    }
    return rates;
  }
}
