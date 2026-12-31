// Copyright Cloudfort. All Rights Reserved.

import 'dart:typed_data';

import 'package:cloudfort_callum/src/audio/mix_engine.dart';
import 'package:cloudfort_callum/src/audio/pcm.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

// The mixer runs on a periodic timer. A fake clock drives it here, so a busy test
// machine cannot add or drop ticks and drain a queue the test still needs.
void waitTicks(FakeAsync clock, int count) =>
    clock.elapse(Duration(milliseconds: 12 * count + 5));

void main() {
  late List<Uint8List> written;
  late MixEngine mix;

  setUp(() {
    written = <Uint8List>[];
    mix = MixEngine(
      sampleRate: 48000,
      writePlayback: (Uint8List bytes) => written.add(bytes),
    );
  });

  tearDown(() => mix.stop());

  test('silence is emitted during warm-up, audio after the buffer fills',
      () => fakeAsync((FakeAsync clock) {
    mix.start();
    waitTicks(clock, 3);
    expect(written, isNotEmpty);
    // All-silent ticks while the queue was empty.
    final first = Int16List.view(
        written.first.buffer, written.first.offsetInBytes, written.first.length ~/ 2);
    expect(first.every((int s) => s == 0), isTrue);

    // Fill past the ~320 ms warm-up gate (15360 samples at 48 kHz). The
    // buffer is deliberately larger than the tick count below consumes so the
    // final tick cannot run dry if the periodic timer fires a few extra times.
    mix.enqueuePeerAudio('a', Int16List.fromList(List<int>.filled(40000, 400)));
    waitTicks(clock, 40);
    final withAudio = written.last;
    expect(withAudio, isNotNull);
    final last = Int16List.view(withAudio.buffer,
        withAudio.offsetInBytes, withAudio.length ~/ 2);
    expect(last.any((int s) => s != 0), isTrue);
  }));

  test('spatial gains pan a peer right and slew toward the target', () => fakeAsync((FakeAsync clock) {
    // Queued well past the warm-up gate, so written[0] is the silent warm-up
    // tick and written[1] is the very first mixed tick.
    mix.enqueuePeerAudio('right', Int16List.fromList(List<int>.filled(40000, 1000)));
    mix.setPeerGains('right', 0.0, 1.0);
    mix.start();
    waitTicks(clock, 12);
    mix.stop();

    int earSum(Uint8List tick, int channel) {
      final Int16List s = Pcm.fromBytes(tick);
      var total = 0;
      for (var i = channel; i < s.length; i += 2) {
        total += s[i].abs();
      }
      return total;
    }

    expect(written.length, greaterThanOrEqualTo(3));
    // First mixed tick: the left gain has taken ONE slew step (1.0 → 0.75),
    // not a hard jump to zero — that is the no-click contract.
    final firstLeft = earSum(written[1], 0);
    final lastLeft = earSum(written.last, 0);
    expect(firstLeft, greaterThan(0));
    expect(lastLeft, lessThan(firstLeft)); // still gliding toward the target
    expect(earSum(written.last, 1), greaterThan(lastLeft)); // right dominates
  }));

  test('multiple peers accumulate into one mix', () => fakeAsync((FakeAsync clock) {
    // 20 000 samples each ≈ 416 ms of audio; the wait below must stay well
    // under that so both queues are still feeding the final tick.
    mix.enqueuePeerAudio('a', Int16List.fromList(List<int>.filled(20000, 600)));
    mix.enqueuePeerAudio('b', Int16List.fromList(List<int>.filled(20000, 600)));
    mix.start();
    waitTicks(clock, 20);
    mix.stop();

    final samples =
        Pcm.fromBytes(written.last);
    // Two peers at full gain add, they do not replace each other; the exact
    // value depends on how much each queue drained, but any nonzero frame
    // carries both contributions, so amplitude exceeds either alone.
    final peak = samples.map((int s) => s.abs()).reduce((int a, int b) => a > b ? a : b);
    expect(peak, greaterThan(600)); // both queues contributed
  }));

  test('removePeer stops its contribution', () => fakeAsync((FakeAsync clock) {
    mix.enqueuePeerAudio('gone', Int16List.fromList(List<int>.filled(20000, 1000)));
    mix.start();
    waitTicks(clock, 5);
    mix.removePeer('gone');
    written.clear();
    waitTicks(clock, 3);
    mix.stop();
    for (final Uint8List tick in written) {
      final s = Int16List.view(tick.buffer, tick.offsetInBytes, tick.length ~/ 2);
      expect(s.every((int v) => v == 0), isTrue);
    }
  }));
}
