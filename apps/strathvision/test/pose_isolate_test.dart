import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:analysis_engine/analysis_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:strathvision/vision/athlete.dart';
import 'package:strathvision/vision/blazepose.dart';
import 'package:strathvision/vision/frame_grabber.dart';
import 'package:strathvision/vision/person_detector.dart';
import 'package:strathvision/vision/pose_math.dart';
import 'package:strathvision/vision/pose_service.dart';

/// Top-level factory sendable across [Isolate.spawn].
CvIsolateBackend _createTestBackend() => _FakeIsolateBackend();

/// Fake CV backend that runs inside the spawned worker isolate and proves
/// preprocessing + inference execute off the root isolate.
class _FakeIsolateBackend implements CvIsolateBackend {
  int _step = 0;

  @override
  List<PersonBox> detect(
    VideoFrame frame, {
    int quarterTurns = 0,
    double threshold = 0.4,
  }) {
    if (Isolate.current.debugName == 'main') {
      throw StateError('CV backend must not execute on the main isolate');
    }
    // Frame marker: frame.bgra[3] == 0 means "empty frame (no people)".
    if (frame.bgra[3] == 0) return const [];
    return const [PersonBox(0.2, 0.1, 0.8, 0.9, 0.92)];
  }

  @override
  BlazePoseOutput pose(Float32List input) {
    if (Isolate.current.debugName == 'main') {
      throw StateError('CV pose inference must not execute on the main isolate');
    }
    _step++;
    // Verify orientation from the cropped 256x256 RGB input:
    // top (y=32, x=128) is red (R≈1, B≈0), bottom (y=224, x=128) is blue (B≈1).
    final topRed = input[(32 * poseInputSize + 128) * 3];
    final topBlue = input[(32 * poseInputSize + 128) * 3 + 2];
    final botBlue = input[(224 * poseInputSize + 128) * 3 + 2];
    final upright = topRed > 0.8 && topBlue < 0.2 && botBlue > 0.8;

    final landmarks = List<double>.filled(39 * 5, 0);
    for (var i = 0; i < 39; i++) {
      landmarks[i * 5 + 3] = 5.0; // visibility logit
      landmarks[i * 5 + 4] = 5.0; // presence logit
    }
    void setPt(int idx, double x, double y) {
      landmarks[idx * 5] = x;
      landmarks[idx * 5 + 1] = y;
    }

    if (upright) {
      setPt(11, 118, 96);
      setPt(12, 138, 96);
      setPt(23, 118, 160);
      setPt(24, 138, 160);
      final swing = (_step.isEven ? 16.0 : -16.0);
      setPt(15, 110 + swing, 128);
      setPt(16, 146 + swing, 128);
      setPt(33, 128, 128);
      setPt(34, 128, 64);
    } else {
      // Sideways pose: hips and shoulders horizontal -> uprightScore == 0.
      setPt(11, 96, 128);
      setPt(12, 96, 128);
      setPt(23, 160, 128);
      setPt(24, 160, 128);
      setPt(33, 128, 128);
      setPt(34, 128, 64);
    }

    final world = List<double>.filled(39 * 3, 0);
    world[11 * 3 + 1] = -0.5;
    world[12 * 3 + 1] = -0.5;
    world[23 * 3 + 1] = 0.0;
    world[24 * 3 + 1] = 0.0;

    return BlazePoseOutput(landmarks, upright ? 0.95 : 0.2, world);
  }

  @override
  void release() {}
}

VideoFrame _makeTestFrame({required bool hasPerson}) {
  const w = 16, h = 16;
  final bgra = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 4;
      if (y < h ~/ 2) {
        bgra[i + 2] = 255; // R top
      } else {
        bgra[i] = 255; // B bottom
      }
      bgra[i + 3] = hasPerson ? 255 : 0;
    }
  }
  return VideoFrame(bgra, w, h, w * 4);
}

class _FakePoseGrabber implements PoseGrabber {
  _FakePoseGrabber({this.personFromFrame = 0});

  final int personFromFrame;
  bool closed = false;

  @override
  Future<VideoFrame?> frameIndex(int index, {required double fps}) async {
    return _makeTestFrame(hasPerson: index >= personFromFrame);
  }

  @override
  Future<VideoFrame?> frameAt(Duration t, {double fps = 30}) async {
    final frame = (t.inMicroseconds * fps / 1e6).round();
    return _makeTestFrame(hasPerson: frame >= personFromFrame);
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

void main() {
  test('PoseService executes CV in a worker isolate and replays cached landmarks', () async {
    var openCount = 0;
    final grabbers = <_FakePoseGrabber>[];
    final service = PoseService(
      maxSampleRate: 10,
      workerFactory: () => PoseService.createIsolateWorkerForTest(_createTestBackend),
      openGrabber: (_) async {
        openCount++;
        final g = _FakePoseGrabber();
        grabbers.add(g);
        return g;
      },
    );
    addTearDown(service.dispose);

    const clip = ClipSource(
      clipId: 'iso-clip',
      path: '/fake/iso.mp4',
      durationMs: 10000,
      fps: 10,
    );

    final progressEvents = <double>[];
    final landmarks = <PoseLandmarkFrame>[];
    final track = await service.trackAthleteCancellable(
      clip,
      sourceKey: 'hash-1',
      onProgress: progressEvents.add,
      onLandmarks: (frame, xy, width, height) =>
          landmarks.add(PoseLandmarkFrame(frame: frame, xy: xy, width: width, height: height)),
    );

    expect(track.track.frames, isNotEmpty);
    expect(track.target, isNotNull);
    expect(track.target!.quarterTurns, 0);
    expect(landmarks, isNotEmpty);
    expect(landmarks.first.xy, hasLength(66));
    expect(landmarks.first.width, 16);
    expect(landmarks.first.height, 16);
    expect(progressEvents, isNotEmpty);
    expect(progressEvents.last, closeTo(1.0, 1e-6));
    expect(service.progress.value, isNull);
    expect(grabbers.every((g) => g.closed), isTrue);

    // Cache hit must replay onLandmarks without opening the grabber again.
    final opensAfterFirst = openCount;
    final replayed = <PoseLandmarkFrame>[];
    final cached = await service.trackAthleteCancellable(
      clip,
      sourceKey: 'hash-1',
      onLandmarks: (frame, xy, width, height) =>
          replayed.add(PoseLandmarkFrame(frame: frame, xy: xy, width: width, height: height)),
    );
    expect(openCount, opensAfterFirst);
    expect(replayed, hasLength(landmarks.length));
    expect(cached.track.frames.length, track.track.frames.length);
  });

  test('CancellationToken aborts pre-cancelled and mid-run without caching partial tracks', () async {
    var openCount = 0;
    final grabbers = <_FakePoseGrabber>[];
    final service = PoseService(
      maxSampleRate: 10,
      workerFactory: () => PoseService.createIsolateWorkerForTest(_createTestBackend),
      openGrabber: (_) async {
        openCount++;
        final g = _FakePoseGrabber();
        grabbers.add(g);
        return g;
      },
    );
    addTearDown(service.dispose);

    const clip = ClipSource(
      clipId: 'cancel-clip',
      path: '/fake/cancel.mp4',
      durationMs: 10000,
      fps: 10,
    );

    final preCancelled = CancellationToken()..cancel();
    await expectLater(
      service.trackAthleteCancellable(clip, sourceKey: 'cancel-key', cancel: preCancelled),
      throwsA(isA<AnalysisCancelledException>()),
    );
    expect(openCount, 0);

    // Mid-run cancel during progress reporting.
    final midToken = CancellationToken();
    await expectLater(
      service.trackAthleteCancellable(
        clip,
        sourceKey: 'cancel-key',
        cancel: midToken,
        onProgress: (p) {
          if (p > 0.2) midToken.cancel();
        },
      ),
      throwsA(isA<AnalysisCancelledException>()),
    );
    expect(grabbers.every((g) => g.closed), isTrue);
    expect(service.progress.value, isNull);

    // Partial track was not cached: a fresh run with the same key completes.
    final completed = await service.trackAthleteCancellable(clip, sourceKey: 'cancel-key');
    expect(completed.track.frames, isNotEmpty);
  });

  test('cancelling one run does not zero out another active run progress', () async {
    final gate = Completer<void>();
    var firstCancelled = false;
    final gatedService = PoseService(
      maxSampleRate: 10,
      quarterTurns: 0,
      workerFactory: () => PoseService.createIsolateWorkerForTest(_createTestBackend),
      openGrabber: (path) async => _GatedPoseGrabber(
        waitAtFrame: path == '/slow.mp4' ? 5 : null,
        gate: gate,
      ),
    );
    addTearDown(gatedService.dispose);

    final token1 = CancellationToken();
    const slowClip = ClipSource(
      clipId: 'slow',
      path: '/slow.mp4',
      durationMs: 6000,
      fps: 10,
    );
    const fastClip = ClipSource(
      clipId: 'fast',
      path: '/fast.mp4',
      durationMs: 6000,
      fps: 10,
    );

    final run1 = gatedService.trackAthleteCancellable(
      fastClip,
      cancel: token1,
      onProgress: (p) {
        if (!firstCancelled && p > 0.1) {
          firstCancelled = true;
          token1.cancel();
        }
      },
    );
    // Start run 2 (progress updates before pausing at frame 5).
    final run2 = gatedService.trackAthleteCancellable(slowClip);

    await expectLater(run1, throwsA(isA<AnalysisCancelledException>()));
    // Run 2 is still active, so progress must remain non-null.
    expect(gatedService.progress.value, isNotNull);

    gate.complete();
    final res2 = await run2;
    expect(res2.track.frames, isNotEmpty);
    expect(gatedService.progress.value, isNull);
  });

  test('worker init failure recovers cleanly on retry', () async {
    var attempts = 0;
    final service = PoseService(
      quarterTurns: 0,
      maxSampleRate: 10,
      workerFactory: () async {
        attempts++;
        if (attempts == 1) throw StateError('model bytes failed');
        return PoseService.createIsolateWorkerForTest(_createTestBackend);
      },
      openGrabber: (_) async => _FakePoseGrabber(),
    );
    addTearDown(service.dispose);

    const clip = ClipSource(
      clipId: 'retry',
      path: '/retry.mp4',
      durationMs: 5000,
      fps: 10,
    );

    await expectLater(service.trackAthleteCancellable(clip), throwsA(isA<StateError>()));
    final recovered = await service.trackAthleteCancellable(clip);
    expect(attempts, 2);
    expect(recovered.track.frames, isNotEmpty);
  });

  test('explicit target extends pick window past 3 * pickWindowSeconds for late entrants', () async {
    final service = PoseService(
      maxSampleRate: 10,
      quarterTurns: 0,
      workerFactory: () => PoseService.createIsolateWorkerForTest(_createTestBackend),
      openGrabber: (_) async => _FakePoseGrabber(personFromFrame: 140),
    );
    addTearDown(service.dispose);

    const clip = ClipSource(
      clipId: 'late-entrant',
      path: '/late.mp4',
      durationMs: 20000,
      fps: 10,
    );
    final track = await service.trackAthleteCancellable(
      clip,
      target: const AthleteTarget(quarterTurns: 0, frame: 150, x: 0.5, y: 0.5),
    );

    expect(track.track.frames, isNotEmpty);
    expect(track.candidatesFrame, 150);
  });

  test('explicit target in final unsampled interval before window boundary still extends', () async {
    final service = PoseService(
      maxSampleRate: 15,
      quarterTurns: 0,
      workerFactory: () => PoseService.createIsolateWorkerForTest(_createTestBackend),
      openGrabber: (_) async => _FakePoseGrabber(personFromFrame: 470),
    );
    addTearDown(service.dispose);

    // durationMs=20000, fps=30 -> n=600, maxSampleRate=15 -> step=2.
    // Pick window boundary after 3 windows is 480; frame 478 < 479 < windowEnd 480.
    const clip = ClipSource(
      clipId: 'window-boundary-target',
      path: '/boundary.mp4',
      durationMs: 20000,
      fps: 30,
    );
    final track = await service.trackAthleteCancellable(
      clip,
      target: const AthleteTarget(quarterTurns: 0, frame: 479, x: 0.5, y: 0.5),
    );

    expect(track.track.frames, isNotEmpty);
    expect(track.candidatesFrame, 479);
  });

  test('peopleAt executes in worker isolate and honors cancellation', () async {
    final grabbers = <_FakePoseGrabber>[];
    final service = PoseService(
      workerFactory: () => PoseService.createIsolateWorkerForTest(_createTestBackend),
      openGrabber: (_) async {
        final g = _FakePoseGrabber();
        grabbers.add(g);
        return g;
      },
    );
    addTearDown(service.dispose);

    const clip = ClipSource(
      clipId: 'people-at',
      path: '/people.mp4',
      durationMs: 5000,
      fps: 10,
    );

    final shown = await service.peopleAt(clip, 10, 0);
    expect(shown, isNotNull);
    expect(shown!.people, hasLength(1));
    expect(grabbers.single.closed, isTrue);

    final cancel = CancellationToken()..cancel();
    await expectLater(
      service.peopleAt(clip, 10, 0, cancel: cancel),
      throwsA(isA<AnalysisCancelledException>()),
    );
  });

  test('dispose during in-flight trackAthleteCancellable never touches disposed ValueNotifier', () async {
    final frameGate = Completer<void>();
    final pausedAtFrame = Completer<void>();
    final grabber = _PauseOnceGrabber(
      pauseAt: 2,
      paused: pausedAtFrame,
      gate: frameGate,
    );
    final service = PoseService(
      maxSampleRate: 10,
      quarterTurns: 0,
      workerFactory: () => PoseService.createIsolateWorkerForTest(_createTestBackend),
      openGrabber: (_) async => grabber,
    );

    const clip = ClipSource(
      clipId: 'dispose-inflight',
      path: '/dispose.mp4',
      durationMs: 6000,
      fps: 10,
    );

    final run = service.trackAthleteCancellable(clip);
    await pausedAtFrame.future;

    // Dispose completes (disposing progress ValueNotifier) while run is paused on frameIndex.
    await service.dispose();
    frameGate.complete();

    Object? caught;
    try {
      await run;
    } catch (e) {
      caught = e;
    }
    expect(caught, isA<StateError>());
    expect(caught.toString(), isNot(contains('ValueNotifier')));
    expect(grabber.closed, isTrue);
  });

  test('dispose inside onProgress callback does not touch disposed ValueNotifier', () async {
    final service = PoseService(
      maxSampleRate: 10,
      quarterTurns: 0,
      workerFactory: () => PoseService.createIsolateWorkerForTest(_createTestBackend),
      openGrabber: (_) async => _FakePoseGrabber(),
    );

    const clip = ClipSource(
      clipId: 'dispose-onprogress',
      path: '/dispose-cb.mp4',
      durationMs: 6000,
      fps: 10,
    );

    Object? caught;
    try {
      await service.trackAthleteCancellable(
        clip,
        onProgress: (_) {
          unawaited(service.dispose());
        },
      );
    } catch (e) {
      caught = e;
    }
    expect(caught, isA<StateError>());
    expect(caught.toString(), isNot(contains('ValueNotifier')));
  });
}

class _PauseOnceGrabber extends _FakePoseGrabber {
  _PauseOnceGrabber({
    required this.pauseAt,
    required this.paused,
    required this.gate,
  });

  final int pauseAt;
  final Completer<void> paused;
  final Completer<void> gate;

  @override
  Future<VideoFrame?> frameIndex(int index, {required double fps}) async {
    if (index == pauseAt && !paused.isCompleted) {
      paused.complete();
      await gate.future;
    }
    return super.frameIndex(index, fps: fps);
  }
}

class _GatedPoseGrabber extends _FakePoseGrabber {
  _GatedPoseGrabber({this.waitAtFrame, required this.gate});

  final int? waitAtFrame;
  final Completer<void> gate;

  @override
  Future<VideoFrame?> frameIndex(int index, {required double fps}) async {
    if (waitAtFrame != null && index >= waitAtFrame!) {
      await gate.future;
    }
    return super.frameIndex(index, fps: fps);
  }
}
