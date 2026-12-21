/// Tests for ResizeDebouncer — verifies coalescing, dedup, max delay,
/// flushNow, and safe disposal without real PTY or device.
library;

import 'package:afk_host/services/terminal_resize_debouncer.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  /// Helper that collects flushed dimensions into [sink].
  ResizeDebouncer makeDebouncer(List<(int, int)> sink) {
    return ResizeDebouncer(onFlush: (cols, rows) => sink.add((cols, rows)));
  }

  group('ResizeDebouncer', () {
    // -----------------------------------------------------------------
    // Basic coalescing
    // -----------------------------------------------------------------
    test('debounces burst to trailing edge', () {
      FakeAsync().run((fake) {
        final flushed = <(int, int)>[];
        final d = makeDebouncer(flushed);

        d.enqueue(80, 24);
        d.enqueue(81, 24);
        d.enqueue(82, 24);
        expect(flushed, isEmpty);

        // Not enough time yet.
        fake.elapse(const Duration(milliseconds: 100));
        expect(flushed, isEmpty);

        // Pass the debounce threshold.
        fake.elapse(const Duration(milliseconds: 60));
        expect(flushed, [(82, 24)]);

        d.dispose();
      });
    });

    test('single enqueue flushes after debounce', () {
      FakeAsync().run((fake) {
        final flushed = <(int, int)>[];
        final d = makeDebouncer(flushed);

        d.enqueue(100, 40);
        expect(flushed, isEmpty);

        fake.elapse(const Duration(milliseconds: 200));
        expect(flushed, [(100, 40)]);

        d.dispose();
      });
    });

    // -----------------------------------------------------------------
    // Dedup — identical dimensions
    // -----------------------------------------------------------------
    test('suppresses repeated identical dimensions', () {
      FakeAsync().run((fake) {
        final flushed = <(int, int)>[];
        final d = makeDebouncer(flushed);

        d.enqueue(80, 24);
        fake.elapse(const Duration(milliseconds: 200));
        expect(flushed, [(80, 24)]);

        // Same dimensions again.
        d.enqueue(80, 24);
        fake.elapse(const Duration(milliseconds: 200));
        expect(flushed, [(80, 24)]); // no new flush

        d.dispose();
      });
    });

    test('suppresses duplicate enqueues within same burst', () {
      FakeAsync().run((fake) {
        final flushed = <(int, int)>[];
        final d = makeDebouncer(flushed);

        d.enqueue(80, 24);
        d.enqueue(80, 24); // duplicate
        d.enqueue(80, 24); // duplicate
        fake.elapse(const Duration(milliseconds: 200));

        // Should still flush — the final distinct value was 80×24.
        // But wait: 80×24 was the first enqueue, so subsequent duplicates
        // are suppressed entirely. Flush fires for the first enqueue's
        // pending value.
        expect(flushed, [(80, 24)]);

        d.dispose();
      });
    });

    // -----------------------------------------------------------------
    // Max delay — bounded postponement
    // -----------------------------------------------------------------
    test('max delay bounds continuous updates', () {
      FakeAsync().run((fake) {
        final flushed = <(int, int)>[];
        final d = makeDebouncer(flushed);

        // Simulate a continuous drag: new value every 100 ms (so debounce
        // never settles).
        d.enqueue(80, 24);
        fake.elapse(const Duration(milliseconds: 100));
        d.enqueue(81, 24);
        fake.elapse(const Duration(milliseconds: 100));
        d.enqueue(82, 24);
        fake.elapse(const Duration(milliseconds: 100));
        d.enqueue(83, 24);
        fake.elapse(const Duration(milliseconds: 100));
        d.enqueue(84, 24);

        // After 400 ms from first enqueue we still haven't flushed because
        // the debounce keeps resetting. But maxDelay is 500 ms, so we
        // should flush at t=500.
        expect(flushed, isEmpty);

        fake.elapse(const Duration(milliseconds: 110));
        // t=510: max delay fires with whatever is pending.
        expect(flushed, [(84, 24)]);

        // After the max-delay flush, the pending is cleared. Another
        // enqueue starts a fresh burst.
        d.enqueue(85, 24);
        fake.elapse(const Duration(milliseconds: 100));
        d.enqueue(86, 24);
        fake.elapse(const Duration(milliseconds: 160));
        expect(flushed, [(84, 24), (86, 24)]);

        d.dispose();
      });
    });

    // -----------------------------------------------------------------
    // flushNow
    // -----------------------------------------------------------------
    test('flushNow sends pending immediately', () {
      FakeAsync().run((fake) {
        final flushed = <(int, int)>[];
        final d = makeDebouncer(flushed);

        d.enqueue(80, 24);
        d.flushNow();
        // Should flush synchronously (within the same microtask / event).
        expect(flushed, [(80, 24)]);

        // Timers are cancelled; elapsing should not produce a second flush.
        fake.elapse(const Duration(milliseconds: 500));
        expect(flushed, [(80, 24)]);

        d.dispose();
      });
    });

    test('flushNow with no pending is safe', () {
      final flushed = <(int, int)>[];
      final d = makeDebouncer(flushed);

      d.flushNow();
      expect(flushed, isEmpty);

      d.dispose();
    });

    // -----------------------------------------------------------------
    // Disposal
    // -----------------------------------------------------------------
    test('dispose prevents delayed callbacks', () {
      FakeAsync().run((fake) {
        final flushed = <(int, int)>[];
        final d = makeDebouncer(flushed);

        d.enqueue(80, 24);
        d.dispose();

        // The dispose cancels the timer, so elapsing should not flush.
        fake.elapse(const Duration(milliseconds: 500));
        expect(flushed, isEmpty);
      });
    });

    test('dispose is idempotent', () {
      final flushed = <(int, int)>[];
      final d = makeDebouncer(flushed);

      d.enqueue(80, 24);
      d.dispose();
      d.dispose(); // safe
      d.enqueue(100, 40); // silently dropped
      d.flushNow(); // no-op
      expect(flushed, isEmpty);
    });

    // -----------------------------------------------------------------
    // Resetting after flush
    // -----------------------------------------------------------------
    test('clear burst on flush then new burst', () {
      FakeAsync().run((fake) {
        final flushed = <(int, int)>[];
        final d = makeDebouncer(flushed);

        // First burst.
        d.enqueue(80, 24);
        d.enqueue(82, 24);
        fake.elapse(const Duration(milliseconds: 200));
        expect(flushed, [(82, 24)]);

        // Second burst — last sent is 82×24, so 82×24 is suppressed.
        d.enqueue(82, 24);
        fake.elapse(const Duration(milliseconds: 200));
        expect(flushed, [(82, 24)]); // unchanged

        // Third burst — new value flushes.
        d.enqueue(100, 40);
        fake.elapse(const Duration(milliseconds: 200));
        expect(flushed, [(82, 24), (100, 40)]);

        d.dispose();
      });
    });
  });
}
