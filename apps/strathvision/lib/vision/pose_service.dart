import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:analysis_engine/analysis_engine.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'athlete.dart';
import 'blazepose.dart';
import 'frame_grabber.dart';
import 'person_detector.dart';
import 'pose_math.dart';

/// A pose track and how it was obtained: who was followed, and what to
/// offer the user if that was the wrong person.
class AthleteTrack {
  const AthleteTrack({
    required this.track,
    required this.target,
    required this.ambiguous,
    required this.orientationSure,
    required this.candidatesFrame,
    required this.candidates,
  });

  final PoseTrack track;

  /// The person followed (pass it back to re-track the same way), or null
  /// when nobody was found.
  final AthleteTarget? target;

  /// The automatic pick could not tell people apart (two choppers in a
  /// heat, or nobody clearly chopping): ask the user to tap the athlete.
  final bool ambiguous;

  /// The picture's orientation was clear (false: offer to rotate).
  final bool orientationSure;

  /// Clip frame whose people are offered for correction, and those people
  /// (0..1 of the view turned by [target]'s quarter-turns).
  final int candidatesFrame;
  final List<PersonBox> candidates;
}

/// Loads the frame offered for choosing the athlete (injectable for tests).
typedef PeopleLoader = Future<PeopleFrame?> Function(ClipSource clip, int frame, int quarterTurns);

/// One frame offered for choosing the athlete: a display image (RGBA,
/// turned upright) and the people found in it (0..1 of that image).
class PeopleFrame {
  const PeopleFrame({required this.rgba, required this.width, required this.height, required this.people});
  final Uint8List rgba;
  final int width, height;
  final List<PersonBox> people;
}

/// Cooperative cancellation signal for on-device vision work.
class CancellationToken {
  bool _cancelled = false;
  final List<VoidCallback> _listeners = [];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List.of(_listeners)) {
      listener();
    }
    _listeners.clear();
  }

  void addListener(VoidCallback listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }
}

/// Thrown when an in-flight vision analysis is aborted via [CancellationToken].
class AnalysisCancelledException implements Exception {
  const AnalysisCancelledException();

  @override
  String toString() => 'AnalysisCancelledException()';
}

/// Decoded frame source seam (wraps [FrameGrabber] in production).
abstract interface class PoseGrabber {
  Future<VideoFrame?> frameIndex(int index, {required double fps});
  Future<VideoFrame?> frameAt(Duration t, {double fps = 30});
  Future<void> close();
}

class _FrameGrabberAdapter implements PoseGrabber {
  _FrameGrabberAdapter(this._grabber);
  final FrameGrabber _grabber;

  @override
  Future<VideoFrame?> frameIndex(int index, {required double fps}) =>
      _grabber.frameIndex(index, fps: fps);

  @override
  Future<VideoFrame?> frameAt(Duration t, {double fps = 30}) =>
      _grabber.frameAt(t, fps: fps);

  @override
  Future<void> close() => _grabber.close();
}

Future<PoseGrabber?> _defaultOpenGrabber(String path) async {
  final g = await FrameGrabber.open(path);
  return g == null ? null : _FrameGrabberAdapter(g);
}

/// Inference backend executed inside the CV worker isolate.
abstract interface class CvIsolateBackend {
  List<PersonBox> detect(VideoFrame frame, {int quarterTurns = 0, double threshold = 0.4});
  BlazePoseOutput pose(Float32List input);
  void release();
}

class _OnnxCvBackend implements CvIsolateBackend {
  _OnnxCvBackend(this._pose, this._detector);
  final BlazePose _pose;
  final PersonDetector _detector;

  @override
  List<PersonBox> detect(VideoFrame frame, {int quarterTurns = 0, double threshold = 0.4}) =>
      _detector.detectSync(frame, quarterTurns: quarterTurns, threshold: threshold);

  @override
  BlazePoseOutput pose(Float32List input) => _pose.inferSync(input);

  @override
  void release() {
    _pose.release();
    _detector.release();
  }
}

/// Sendable state for an existing pick-window candidate.
class PickPrevCandidate {
  const PickPrevCandidate({required this.lastBox, required this.carriedRoi});
  final PersonBox? lastBox;
  final Roi? carriedRoi;
}

class PickDetectionResult {
  const PickDetectionResult({
    required this.candidateIndex,
    required this.presence,
    required this.nextRoi,
    required this.wrist,
    required this.pose,
    required this.xy,
  });

  final int candidateIndex;
  final double presence;
  final Roi? nextRoi;
  final (double, double)? wrist;
  final PoseFrame? pose;
  final List<double>? xy;
}

class PickFrameResult {
  const PickFrameResult({required this.people, required this.detections});
  final List<PersonBox> people;
  final List<PickDetectionResult> detections;
}

class FollowFrameResult {
  const FollowFrameResult({
    required this.pose,
    required this.xy,
    required this.nextRoi,
    required this.nextLast,
    required this.addedHeight,
    required this.nextAnchor,
    required this.nextSeenAt,
    required this.didRecheck,
  });

  final PoseFrame? pose;
  final List<double>? xy;
  final Roi? nextRoi;
  final PersonBox? nextLast;
  final double? addedHeight;
  final (double, double)? nextAnchor;
  final (double, double)? nextSeenAt;
  final bool didRecheck;
}

/// Off-UI-isolate CV worker interface.
abstract interface class CvWorker {
  bool get isClosed;
  Future<Map<int, double>> orientationFrame(VideoFrame frame);
  Future<PickFrameResult> processPickFrame(
    VideoFrame frame,
    int frameIndex,
    int quarterTurns,
    List<PickPrevCandidate> prev,
  );
  Future<FollowFrameResult> processFollowFrame(
    VideoFrame frame,
    int frameIndex,
    int quarterTurns, {
    required Roi? roi,
    required bool recheckDue,
    required PersonBox last,
    required double typicalHeight,
    required (double, double)? anchor,
    required (double, double)? seenAt,
    required bool allowFindAgain,
  });
  Future<PeopleFrame> peopleAtFrame(VideoFrame frame, int quarterTurns);
  Future<void> dispose();
}

sealed class _CvRequest {
  const _CvRequest(this.id);
  final int id;
}

class _CvInitRequest {
  const _CvInitRequest({
    required this.poseBytes,
    required this.detectorBytes,
    required this.backendFactory,
  });

  final TransferableTypedData? poseBytes;
  final TransferableTypedData? detectorBytes;
  final CvIsolateBackend Function()? backendFactory;
}

class _CvInitResponse {
  const _CvInitResponse({required this.ok, this.error});
  final bool ok;
  final String? error;
}

class _CvOrientationRequest extends _CvRequest {
  const _CvOrientationRequest(super.id, this.bgra, this.width, this.height, this.stride);
  final TransferableTypedData bgra;
  final int width, height, stride;
}

class _CvPickRequest extends _CvRequest {
  const _CvPickRequest(
    super.id,
    this.bgra,
    this.width,
    this.height,
    this.stride,
    this.frameIndex,
    this.quarterTurns,
    this.prev,
  );
  final TransferableTypedData bgra;
  final int width, height, stride, frameIndex, quarterTurns;
  final List<PickPrevCandidate> prev;
}

class _CvFollowRequest extends _CvRequest {
  const _CvFollowRequest(
    super.id,
    this.bgra,
    this.width,
    this.height,
    this.stride,
    this.frameIndex,
    this.quarterTurns,
    this.roi,
    this.recheckDue,
    this.last,
    this.typicalHeight,
    this.anchor,
    this.seenAt,
    this.allowFindAgain,
  );
  final TransferableTypedData bgra;
  final int width, height, stride, frameIndex, quarterTurns;
  final Roi? roi;
  final bool recheckDue;
  final PersonBox last;
  final double typicalHeight;
  final (double, double)? anchor;
  final (double, double)? seenAt;
  final bool allowFindAgain;
}

class _CvPeopleRequest extends _CvRequest {
  const _CvPeopleRequest(super.id, this.bgra, this.width, this.height, this.stride, this.quarterTurns);
  final TransferableTypedData bgra;
  final int width, height, stride, quarterTurns;
}

class _CvPeopleWireResult {
  const _CvPeopleWireResult(this.rgba, this.width, this.height, this.people);
  final TransferableTypedData rgba;
  final int width, height;
  final List<PersonBox> people;
}

class _CvDisposeRequest extends _CvRequest {
  const _CvDisposeRequest(super.id);
}

class _CvResponse {
  const _CvResponse({required this.id, this.result, this.error});
  final int id;
  final Object? result;
  final String? error;
}

(Roi, BlazePoseOutput) _fromBoxSync(
  PersonBox b,
  FrameView view,
  BlazePoseOutput Function(Roi) poseAt,
) {
  final box = PoseService._roiFor(b, view);
  final first = poseAt(box);
  if (first.presence < 0.5) return (box, first);
  final refined = roiFromLandmarks(first.landmarks, box);
  final second = poseAt(refined);
  return second.presence >= 0.5 ? (refined, second) : (box, first);
}

void _cvIsolateEntry(SendPort mainPort) {
  final workerPort = ReceivePort();
  mainPort.send(workerPort.sendPort);
  CvIsolateBackend? backend;

  workerPort.listen((Object? message) {
    if (message is _CvInitRequest) {
      try {
        if (message.backendFactory != null) {
          backend = message.backendFactory!();
        } else {
          final poseBytes = message.poseBytes!.materialize().asUint8List();
          final detBytes = message.detectorBytes!.materialize().asUint8List();
          ensureOrtEnv();
          backend = _OnnxCvBackend(
            BlazePose.load(poseBytes),
            PersonDetector.load(detBytes),
          );
        }
        mainPort.send(const _CvInitResponse(ok: true));
      } catch (error, stack) {
        mainPort.send(_CvInitResponse(ok: false, error: '$error\n$stack'));
      }
      return;
    }
    if (message is _CvDisposeRequest) {
      try {
        backend?.release();
      } finally {
        backend = null;
        workerPort.close();
        mainPort.send(_CvResponse(id: message.id, result: null));
      }
      return;
    }
    final b = backend;
    if (b == null) {
      if (message is _CvRequest) {
        mainPort.send(_CvResponse(id: message.id, error: 'CV worker is not initialized.'));
      }
      return;
    }
    if (message is _CvOrientationRequest) {
      try {
        final bgra = message.bgra.materialize().asUint8List();
        final frame = VideoFrame(bgra, message.width, message.height, message.stride);
        final scores = <int, double>{0: 0, 1: 0, 3: 0};
        for (final q in const [0, 1, 3]) {
          final view = FrameView(frame.width, frame.height, q);
          var best = 0.0;
          for (final box in b.detect(frame, quarterTurns: q, threshold: 0.25).take(5)) {
            final out = b.pose(cropToInput(
              frame.bgra,
              frame.width,
              frame.height,
              PoseService._roiFor(box, view),
              stride: frame.stride,
              quarterTurns: q,
            ));
            best = math.max(best, uprightScore(box, out.presence, out.landmarks));
          }
          scores[q] = best;
        }
        mainPort.send(_CvResponse(id: message.id, result: scores));
      } catch (error, stack) {
        mainPort.send(_CvResponse(id: message.id, error: '$error\n$stack'));
      }
      return;
    }
    if (message is _CvPickRequest) {
      try {
        final bgra = message.bgra.materialize().asUint8List();
        final img = VideoFrame(bgra, message.width, message.height, message.stride);
        final q = message.quarterTurns;
        final view = FrameView(img.width, img.height, q);
        final people = b
            .detect(img, quarterTurns: q, threshold: 0.25)
            .take(PoseService.maxCandidates)
            .toList();
        final tempCandidates = <Candidate>[
          for (var i = 0; i < message.prev.length; i++)
            Candidate(i)
              ..samples.addAll([
                if (message.prev[i].lastBox case final box?) CandidateSample(0, box, 1, null),
              ]),
        ];
        final who = assignDetections(tempCandidates, people);
        BlazePoseOutput poseAt(Roi r) => b.pose(
              cropToInput(img.bgra, img.width, img.height, r, stride: img.stride, quarterTurns: q),
            );
        final detections = <PickDetectionResult>[];
        for (var d = 0; d < people.length; d++) {
          final candIdx = who[d];
          final carried = candIdx < message.prev.length ? message.prev[candIdx].carriedRoi : null;
          final useCarried = carried != null && PoseService._inside(people[d], carried, view);
          Roi roi;
          BlazePoseOutput out;
          if (useCarried) {
            roi = carried;
            out = poseAt(roi);
            if (out.presence < 0.5) (roi, out) = _fromBoxSync(people[d], view, poseAt);
          } else {
            (roi, out) = _fromBoxSync(people[d], view, poseAt);
          }
          final ok = out.presence >= 0.5;
          detections.add(PickDetectionResult(
            candidateIndex: candIdx,
            presence: out.presence,
            nextRoi: ok ? roiFromLandmarks(out.landmarks, roi) : null,
            wrist: ok ? wristsFromHips(out.landmarks) : null,
            pose: ok
                ? poseFrameFromBlazePose(
                    message.frameIndex,
                    out.world,
                    out.visibility,
                    out.landmarkPresence,
                  )
                : null,
            xy: ok ? PoseService._frameXy(out.landmarks, roi, view) : null,
          ));
        }
        mainPort.send(_CvResponse(
          id: message.id,
          result: PickFrameResult(people: people, detections: detections),
        ));
      } catch (error, stack) {
        mainPort.send(_CvResponse(id: message.id, error: '$error\n$stack'));
      }
      return;
    }
    if (message is _CvFollowRequest) {
      try {
        final bgra = message.bgra.materialize().asUint8List();
        final img = VideoFrame(bgra, message.width, message.height, message.stride);
        final q = message.quarterTurns;
        final view = FrameView(img.width, img.height, q);
        BlazePoseOutput poseAt(Roi r) => b.pose(
              cropToInput(img.bgra, img.width, img.height, r, stride: img.stride, quarterTurns: q),
            );
        var roi = message.roi;
        var out = roi == null ? null : poseAt(roi);
        final lost = out == null || out.presence < 0.5;
        var last = message.last;
        var anchor = message.anchor;
        var seenAt = message.seenAt;
        double? addedHeight;
        final didRecheck = lost || message.recheckDue;
        if (didRecheck) {
          final near = anchor != null && seenAt != null
              ? movedTo(
                  last,
                  last.cx + (seenAt.$1 - anchor.$1) / view.viewWidth,
                  last.cy + (seenAt.$2 - anchor.$2) / view.viewHeight,
                )
              : last;
          final people = b.detect(img, quarterTurns: q, threshold: 0.25);
          var next = continueTrack(near, people, typicalHeight: message.typicalHeight);
          if (next == null && lost && message.allowFindAgain) {
            next = findAgain(near, message.typicalHeight, people);
          }
          if (next != null) {
            last = next;
            addedHeight = next.height;
            if (lost || roi == null || !PoseService._inside(next, roi, view)) {
              final (r, o) = _fromBoxSync(next, view, poseAt);
              roi = r;
              out = o;
            }
            anchor = (roi.cx, roi.cy);
            seenAt = anchor;
          } else if (lost) {
            roi = null;
            out = null;
          }
        }
        PoseFrame? pose;
        List<double>? xy;
        Roi? nextRoi;
        if (out != null && out.presence >= 0.5 && roi != null) {
          pose = poseFrameFromBlazePose(
            message.frameIndex,
            out.world,
            out.visibility,
            out.landmarkPresence,
          );
          xy = PoseService._frameXy(out.landmarks, roi, view);
          nextRoi = roiFromLandmarks(out.landmarks, roi);
          seenAt = (nextRoi.cx, nextRoi.cy);
        }
        mainPort.send(_CvResponse(
          id: message.id,
          result: FollowFrameResult(
            pose: pose,
            xy: xy,
            nextRoi: nextRoi,
            nextLast: last,
            addedHeight: addedHeight,
            nextAnchor: anchor,
            nextSeenAt: seenAt,
            didRecheck: didRecheck,
          ),
        ));
      } catch (error, stack) {
        mainPort.send(_CvResponse(id: message.id, error: '$error\n$stack'));
      }
      return;
    }
    if (message is _CvPeopleRequest) {
      try {
        final bgra = message.bgra.materialize().asUint8List();
        final img = VideoFrame(bgra, message.width, message.height, message.stride);
        final people = b.detect(img, quarterTurns: message.quarterTurns, threshold: 0.25);
        final shown = viewRgba(
          img.bgra,
          img.width,
          img.height,
          stride: img.stride,
          quarterTurns: message.quarterTurns,
        );
        mainPort.send(_CvResponse(
          id: message.id,
          result: _CvPeopleWireResult(
            TransferableTypedData.fromList([shown.rgba]),
            shown.width,
            shown.height,
            people,
          ),
        ));
      } catch (error, stack) {
        mainPort.send(_CvResponse(id: message.id, error: '$error\n$stack'));
      }
      return;
    }
  });
}

class _CvIsolateWorker implements CvWorker {
  _CvIsolateWorker._(
    this._isolate,
    this._sendPort,
    this._receivePort,
    this._exitPort,
    this._errorPort,
  );

  final Isolate _isolate;
  final SendPort _sendPort;
  final ReceivePort _receivePort;
  final ReceivePort _exitPort;
  final ReceivePort _errorPort;
  final Map<int, Completer<Object?>> _pending = {};
  int _nextId = 1;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  static Future<(Uint8List, Uint8List)> _loadAssets() async {
    final pose = (await rootBundle.load(PoseService.modelAsset)).buffer.asUint8List();
    final det = (await rootBundle.load(PoseService.detectorAsset)).buffer.asUint8List();
    return (pose, det);
  }

  static Future<_CvIsolateWorker> create({
    Future<(Uint8List, Uint8List)> Function()? loadModels,
    CvIsolateBackend Function()? backendFactory,
  }) async {
    final receive = ReceivePort();
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    Isolate? isolate;
    try {
      TransferableTypedData? poseTtd;
      TransferableTypedData? detTtd;
      if (backendFactory == null) {
        final (poseBytes, detBytes) = await (loadModels ?? _loadAssets)();
        poseTtd = TransferableTypedData.fromList([poseBytes]);
        detTtd = TransferableTypedData.fromList([detBytes]);
      }
      final portReady = Completer<SendPort>();
      final initReady = Completer<_CvInitResponse>();
      _CvIsolateWorker? worker;
      late final StreamSubscription<Object?> mainSub;
      late final StreamSubscription<Object?> exitSub;
      late final StreamSubscription<Object?> errorSub;

      void failAll(Object error) {
        if (!portReady.isCompleted) portReady.completeError(error);
        if (!initReady.isCompleted) initReady.completeError(error);
        if (worker != null) {
          worker._closed = true;
          for (final c in worker._pending.values) {
            if (!c.isCompleted) c.completeError(error);
          }
          worker._pending.clear();
        }
      }

      mainSub = receive.listen((Object? message) {
        if (message is SendPort) {
          if (!portReady.isCompleted) portReady.complete(message);
        } else if (message is _CvInitResponse) {
          if (!initReady.isCompleted) initReady.complete(message);
        } else if (message is _CvResponse) {
          final completer = worker?._pending.remove(message.id);
          if (completer == null || completer.isCompleted) return;
          if (message.error != null) {
            completer.completeError(StateError(message.error!));
          } else {
            completer.complete(message.result);
          }
        }
      });
      exitSub = exitPort.listen((_) {
        failAll(StateError('CV worker isolate exited unexpectedly.'));
        mainSub.cancel();
        exitSub.cancel();
        errorSub.cancel();
        receive.close();
        exitPort.close();
        errorPort.close();
      });
      errorSub = errorPort.listen((Object? err) {
        failAll(StateError('CV worker isolate error: $err'));
      });

      isolate = await Isolate.spawn(
        _cvIsolateEntry,
        receive.sendPort,
        onExit: exitPort.sendPort,
        onError: errorPort.sendPort,
      );
      final sendPort = await portReady.future;
      sendPort.send(_CvInitRequest(
        poseBytes: poseTtd,
        detectorBytes: detTtd,
        backendFactory: backendFactory,
      ));
      final initResp = await initReady.future;
      if (!initResp.ok) {
        throw StateError(initResp.error ?? 'CV worker failed to initialize.');
      }
      worker = _CvIsolateWorker._(isolate, sendPort, receive, exitPort, errorPort);
      return worker;
    } catch (_) {
      receive.close();
      exitPort.close();
      errorPort.close();
      isolate?.kill(priority: Isolate.immediate);
      rethrow;
    }
  }

  Future<T> _call<T>(_CvRequest Function(int id) build) async {
    if (_closed) throw StateError('CV worker is closed.');
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _sendPort.send(build(id));
    final res = await completer.future;
    return res as T;
  }

  @override
  Future<Map<int, double>> orientationFrame(VideoFrame frame) => _call<Map<int, double>>(
        (id) => _CvOrientationRequest(
          id,
          TransferableTypedData.fromList([frame.bgra]),
          frame.width,
          frame.height,
          frame.stride,
        ),
      );

  @override
  Future<PickFrameResult> processPickFrame(
    VideoFrame frame,
    int frameIndex,
    int quarterTurns,
    List<PickPrevCandidate> prev,
  ) =>
      _call<PickFrameResult>(
        (id) => _CvPickRequest(
          id,
          TransferableTypedData.fromList([frame.bgra]),
          frame.width,
          frame.height,
          frame.stride,
          frameIndex,
          quarterTurns,
          prev,
        ),
      );

  @override
  Future<FollowFrameResult> processFollowFrame(
    VideoFrame frame,
    int frameIndex,
    int quarterTurns, {
    required Roi? roi,
    required bool recheckDue,
    required PersonBox last,
    required double typicalHeight,
    required (double, double)? anchor,
    required (double, double)? seenAt,
    required bool allowFindAgain,
  }) =>
      _call<FollowFrameResult>(
        (id) => _CvFollowRequest(
          id,
          TransferableTypedData.fromList([frame.bgra]),
          frame.width,
          frame.height,
          frame.stride,
          frameIndex,
          quarterTurns,
          roi,
          recheckDue,
          last,
          typicalHeight,
          anchor,
          seenAt,
          allowFindAgain,
        ),
      );

  @override
  Future<PeopleFrame> peopleAtFrame(VideoFrame frame, int quarterTurns) async {
    final wire = await _call<_CvPeopleWireResult>(
      (id) => _CvPeopleRequest(
        id,
        TransferableTypedData.fromList([frame.bgra]),
        frame.width,
        frame.height,
        frame.stride,
        quarterTurns,
      ),
    );
    return PeopleFrame(
      rgba: wire.rgba.materialize().asUint8List(),
      width: wire.width,
      height: wire.height,
      people: wire.people,
    );
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    try {
      await _call<Object?>((id) => _CvDisposeRequest(id)).timeout(const Duration(seconds: 2));
    } catch (_) {
      // Best-effort graceful release before force-closing.
    } finally {
      _closed = true;
      for (final c in _pending.values) {
        if (!c.isCompleted) c.completeError(StateError('CV worker disposed.'));
      }
      _pending.clear();
      _receivePort.close();
      _exitPort.close();
      _errorPort.close();
      _isolate.kill(priority: Isolate.immediate);
    }
  }
}

class _Seen {
  const _Seen(this.pose, this.xy);
  final PoseFrame pose;
  final List<double> xy;
}

/// Turns a clip into a real 3D pose track on this device: find the
/// athlete (person detector + who is chopping), track them, run BlazePose
/// on them, map to the engine's joints.
class PoseService {
  PoseService({
    this.maxSampleRate = 15,
    this.maxSamples = maxPoseSamples,
    this.quarterTurns,
    Future<CvWorker> Function()? workerFactory,
    Future<PoseGrabber?> Function(String path)? openGrabber,
  })  : _workerFactory = workerFactory ?? _CvIsolateWorker.create,
        _openGrabber = openGrabber ?? _defaultOpenGrabber;

  /// Frames per second analysed (clips are sampled down to this).
  final double maxSampleRate;
  final int maxSamples;

  /// Clockwise quarter-turns to apply before tracking, overriding the
  /// automatic orientation (null: automatic). The file's own rotation
  /// metadata is always applied first.
  final int? quarterTurns;

  final Future<CvWorker> Function() _workerFactory;
  final Future<PoseGrabber?> Function(String path) _openGrabber;

  static final PoseService instance = PoseService();
  static const modelAsset = 'assets/models/pose_landmark_full.onnx';
  static const detectorAsset = 'assets/models/yolox_nano.onnx';

  /// Seconds at the start in which everyone is followed to find who is
  /// chopping.
  static const pickWindowSeconds = 4.0;

  /// People followed during the pick, by detector score.
  static const maxCandidates = 5;

  /// While following, the detector re-checks every this many samples.
  static const recheckEvery = 15;

  /// Progress of the running track (0..1), null when idle.
  final ValueNotifier<double?> progress = ValueNotifier<double?>(null);

  Future<CvWorker>? _workerFuture;
  bool _disposed = false;
  int _runSeq = 0;
  int _activeRunId = 0;
  int _activeRuns = 0;
  final Map<String, ({AthleteTrack track, List<PoseLandmarkFrame> landmarks})> _cache = {};

  @visibleForTesting
  static Future<CvWorker> createIsolateWorkerForTest(
    CvIsolateBackend Function() backendFactory,
  ) =>
      _CvIsolateWorker.create(backendFactory: backendFactory);

  Future<CvWorker> _ensureWorker() async {
    if (_disposed) throw StateError('PoseService disposed');
    final existing = _workerFuture;
    if (existing != null) {
      try {
        final w = await existing;
        if (!w.isClosed) return w;
        if (identical(_workerFuture, existing)) _workerFuture = null;
      } catch (_) {
        if (identical(_workerFuture, existing)) _workerFuture = null;
        rethrow;
      }
    }
    final future = () async {
      try {
        final worker = await _workerFactory();
        if (_disposed) {
          await worker.dispose();
          throw StateError('PoseService disposed');
        }
        return worker;
      } catch (_) {
        _workerFuture = null;
        rethrow;
      }
    }();
    _workerFuture = future;
    return future;
  }

  /// The pose track for [clip]; see [trackAthlete].
  Future<PoseTrack> track(
    ClipSource clip, {
    void Function(double progress)? onProgress,
    String? sourceKey,
    AthleteTarget? target,
    void Function(int frame, List<double> xy, int width, int height)? onLandmarks,
    CancellationToken? cancel,
  }) async =>
      (await (cancel == null
              ? trackAthlete(
                  clip,
                  onProgress: onProgress,
                  sourceKey: sourceKey,
                  target: target,
                  onLandmarks: onLandmarks,
                )
              : trackAthleteCancellable(
                  clip,
                  onProgress: onProgress,
                  sourceKey: sourceKey,
                  target: target,
                  onLandmarks: onLandmarks,
                  cancel: cancel,
                )))
          .track;

  /// Finds and tracks the athlete in [clip] (cached per source, duration
  /// and target). With [target], follows that person instead of the
  /// automatic pick. [onLandmarks] receives each tracked frame's 2D
  /// landmarks in frame pixels (33 × x, y) — for overlays and diagnostics.
  Future<AthleteTrack> trackAthlete(
    ClipSource clip, {
    void Function(double progress)? onProgress,
    String? sourceKey,
    AthleteTarget? target,
    void Function(int frame, List<double> xy, int width, int height)? onLandmarks,
  }) =>
      trackAthleteCancellable(
        clip,
        onProgress: onProgress,
        sourceKey: sourceKey,
        target: target,
        onLandmarks: onLandmarks,
      );

  /// Cancellable version of [trackAthlete]. Throws [AnalysisCancelledException]
  /// when aborted via [cancel] without writing partial tracks to cache.
  Future<AthleteTrack> trackAthleteCancellable(
    ClipSource clip, {
    void Function(double progress)? onProgress,
    String? sourceKey,
    AthleteTarget? target,
    void Function(int frame, List<double> xy, int width, int height)? onLandmarks,
    CancellationToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
    if (_disposed) throw StateError('PoseService disposed');
    final key = '${sourceKey ?? clip.path}|${clip.durationMs}|${clip.fps}|$quarterTurns|'
        '${target == null ? '' : target.toJson()}';
    final cached = _cache[key];
    if (cached != null) {
      if (onLandmarks != null) {
        for (final lm in cached.landmarks) {
          if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
          if (_disposed) throw StateError('PoseService disposed');
          onLandmarks(lm.frame, lm.xy, lm.width, lm.height);
        }
      }
      return cached.track;
    }

    final worker = await _ensureWorker();
    if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
    if (_disposed) throw StateError('PoseService disposed');

    final empty = AthleteTrack(
      track: PoseTrack(fps: clip.fps, frames: const []),
      target: null,
      ambiguous: true,
      orientationSure: true,
      candidatesFrame: 0,
      candidates: const [],
    );

    // Orientation: the target's, the override, or detected.
    var orientationSure = true;
    int q;
    if (target != null) {
      q = target.quarterTurns % 4;
    } else if (quarterTurns != null) {
      q = quarterTurns! % 4;
    } else {
      final o = await _orientation(worker, clip, cancel: cancel);
      q = o.quarterTurns;
      orientationSure = o.sure;
    }
    if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
    if (_disposed) throw StateError('PoseService disposed');

    final grabber = await _openGrabber(clip.path);
    if (grabber == null) {
      if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
      if (_disposed) throw StateError('PoseService disposed');
      return empty;
    }

    final runId = ++_runSeq;
    _activeRunId = runId;
    _activeRuns++;
    void reportProgress(double p) {
      if (_disposed) return;
      onProgress?.call(p);
      if (!_disposed && _activeRunId == runId) progress.value = p;
    }

    try {
      if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
      if (_disposed) throw StateError('PoseService disposed');
      final n = clip.frameCount;
      var step = math.max(1, (clip.fps / maxSampleRate).round());
      step = math.max(step, (n / maxSamples).ceil());
      final frames = <PoseFrame>[];
      final landmarkFrames = <PoseLandmarkFrame>[];
      void emit(int f, _Seen s, int w, int h) {
        frames.add(s.pose);
        landmarkFrames.add(PoseLandmarkFrame(frame: f, xy: s.xy, width: w, height: h));
        onLandmarks?.call(f, s.xy, w, h);
      }

      // 1. Pick window: follow everyone, then choose who is chopping.
      final candidates = <Candidate>[];
      final boxesAt = <int, List<PersonBox>>{};
      var windowEnd = math.min(n, (pickWindowSeconds * clip.fps).round());
      var windowSamples = 0;
      Candidate? chosen;
      var ambiguous = false;
      var f = 0, w0 = 0, h0 = 0;
      for (; f < n; f += step) {
        if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
        if (_disposed) throw StateError('PoseService disposed');
        final img = await grabber.frameIndex(f, fps: clip.fps);
        if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
        if (_disposed) throw StateError('PoseService disposed');
        if (img == null) continue;
        w0 = img.width;
        h0 = img.height;
        final prev = [
          for (final c in candidates)
            PickPrevCandidate(
              lastBox: c.samples.isEmpty ? null : c.last,
              carriedRoi: c.state is Roi && c.samples.isNotEmpty && c.samples.last.frame == f - step
                  ? c.state! as Roi
                  : null,
            ),
        ];
        final pickRes = await worker.processPickFrame(img, f, q, prev);
        if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
        if (_disposed) throw StateError('PoseService disposed');
        final people = pickRes.people;
        boxesAt[f] = people;
        windowSamples++;
        for (var d = 0; d < people.length; d++) {
          final det = pickRes.detections[d];
          while (candidates.length <= det.candidateIndex) {
            candidates.add(Candidate(candidates.length));
          }
          final c = candidates[det.candidateIndex];
          c.state = det.nextRoi;
          c.samples.add(CandidateSample(
            f,
            people[d],
            det.presence,
            det.wrist,
            det.pose == null ? null : _Seen(det.pose!, det.xy!),
          ));
        }
        reportProgress((f + 1) / n);
        if (f + step < windowEnd) continue;
        assert(() {
          final tallest = candidates.isEmpty ? 0.0 : candidates.map((c) => c.height).reduce(math.max);
          debugPrint('PoseService pick ${clip.clipId} at f$f ($windowSamples samples): ${[
            for (final c in candidates)
              if (c.samples.length > 2)
                '#${c.id} n${c.samples.length} seen${c.seen(windowSamples).toStringAsFixed(2)} '
                    'h${c.height.toStringAsFixed(2)} x${c.centreX.toStringAsFixed(2)} '
                    'm${c.motion().toStringAsFixed(2)} s${c.score(windowSamples, tallest).toStringAsFixed(2)}'
          ]}');
          return true;
        }());
        if (target != null) {
          if (f >= target.frame || f + step >= n) {
            chosen = selectByPoint(candidates, target.frame, target.x, target.y);
          }
        } else {
          final r = pickAthlete(candidates, windowSamples);
          chosen = r.pick;
          ambiguous = r.ambiguous;
        }
        // Nobody yet (e.g. walking in): keep looking, up to three windows.
        if (chosen == null && windowEnd < math.min(n, 3 * pickWindowSeconds * clip.fps)) {
          windowEnd = math.min(n, windowEnd + (pickWindowSeconds * clip.fps).round());
          continue;
        }
        // Explicit target chosen at a later frame (e.g. via AthletePicker frame stepper).
        if (target != null && chosen == null && windowEnd <= target.frame && windowEnd < n) {
          windowEnd = math.min(n, windowEnd + (pickWindowSeconds * clip.fps).round());
          continue;
        }
        // An empty opening does not make the rest of a recording empty.
        // Search fresh windows so a late entrant is not penalized by all
        // the earlier samples without a person. An explicit target still
        // fails rather than being silently assigned to a later athlete.
        if (target == null && chosen == null && windowEnd < n) {
          candidates.clear();
          boxesAt.clear();
          windowSamples = 0;
          windowEnd = math.min(n, windowEnd + (pickWindowSeconds * clip.fps).round());
          continue;
        }
        f += step;
        break;
      }
      if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
      if (chosen == null) return empty;
      for (final s in chosen.samples) {
        if (s.data case final _Seen seen) emit(s.frame, seen, w0, h0);
      }
      // The frame offered for correction: the chosen person's sample in
      // the middle of the window, with everyone detected there.
      final mid = chosen.samples[chosen.samples.length ~/ 2];
      final chosenTarget = target ??
          AthleteTarget(quarterTurns: q, frame: mid.frame, x: mid.box.cx, y: mid.box.cy);
      final offered = target?.frame ?? mid.frame;

      // 2. Follow the chosen person: pose region from their landmarks;
      // the detector re-checks who it is every second, and finds them
      // again (only near where they were) when the pose is lost.
      var last = chosen.last;
      Roi? roi = chosen.samples.last.frame == f - step && chosen.state is Roi ? chosen.state! as Roi : null;
      final heights = [for (final s in chosen.samples) s.box.height];
      (double, double)? anchor = roi == null ? null : (roi.cx, roi.cy);
      (double, double)? seenAt = anchor;
      var sinceCheck = 0, lostFor = 0;
      for (; f < n; f += step) {
        if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
        if (_disposed) throw StateError('PoseService disposed');
        final img = await grabber.frameIndex(f, fps: clip.fps);
        if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
        if (_disposed) throw StateError('PoseService disposed');
        if (img == null) continue;
        final typical = median(heights.length > 9 ? heights.sublist(heights.length - 9) : heights);
        final followRes = await worker.processFollowFrame(
          img,
          f,
          q,
          roi: roi,
          recheckDue: sinceCheck + 1 >= recheckEvery,
          last: last,
          typicalHeight: typical,
          anchor: anchor,
          seenAt: seenAt,
          allowFindAgain: lostFor * step / clip.fps >= 1,
        );
        if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
        if (_disposed) throw StateError('PoseService disposed');
        if (followRes.didRecheck) {
          sinceCheck = 0;
        } else {
          sinceCheck++;
        }
        if (followRes.nextLast != null) last = followRes.nextLast!;
        if (followRes.addedHeight != null) heights.add(followRes.addedHeight!);
        anchor = followRes.nextAnchor;
        seenAt = followRes.nextSeenAt;
        if (followRes.pose != null && followRes.xy != null) {
          emit(f, _Seen(followRes.pose!, followRes.xy!), img.width, img.height);
          roi = followRes.nextRoi;
          lostFor = 0;
        } else {
          roi = null;
          lostFor++;
        }
        reportProgress((f + 1) / n);
      }
      if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
      if (_disposed) throw StateError('PoseService disposed');
      final result = AthleteTrack(
        track: PoseTrack(fps: clip.fps, frames: frames),
        target: chosenTarget,
        ambiguous: target == null && ambiguous,
        orientationSure: orientationSure,
        candidatesFrame: offered,
        candidates: boxesAt[offered] ?? const [],
      );
      if (_cache.length > 32) _cache.remove(_cache.keys.first);
      _cache[key] = (track: result, landmarks: landmarkFrames);
      return result;
    } finally {
      _activeRuns--;
      if (!_disposed && _activeRuns == 0) {
        progress.value = null;
      }
      await grabber.close();
    }
  }

  /// The people at clip frame [frame], turned by [quarterTurns], with a
  /// display image: what the athlete picker shows. Null when the frame
  /// cannot be decoded.
  Future<PeopleFrame?> peopleAt(
    ClipSource clip,
    int frame,
    int quarterTurns, {
    CancellationToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
    final worker = await _ensureWorker();
    if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
    if (_disposed) throw StateError('PoseService disposed');
    final g = await _openGrabber(clip.path);
    if (g == null) {
      if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
      if (_disposed) throw StateError('PoseService disposed');
      return null;
    }
    try {
      if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
      if (_disposed) throw StateError('PoseService disposed');
      final img = await g.frameAt(
        Duration(microseconds: (frame * 1e6 / clip.fps).round()),
        fps: clip.fps,
      );
      if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
      if (_disposed) throw StateError('PoseService disposed');
      if (img == null) return null;
      final res = await worker.peopleAtFrame(img, quarterTurns);
      if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
      if (_disposed) throw StateError('PoseService disposed');
      return res;
    } finally {
      await g.close();
    }
  }

  /// Releases the worker isolate and clears cached state.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final pending = _workerFuture;
    _workerFuture = null;
    if (pending != null) {
      try {
        final w = await pending;
        await w.dispose();
      } catch (_) {
        // Ignore worker init errors during dispose.
      }
    }
    progress.dispose();
  }

  /// The pose model's region for a person box (0..1 of the view): a
  /// square 1.2× the box's longer side, on its centre.
  static Roi _roiFor(PersonBox b, FrameView view) => Roi(
        b.cx * view.viewWidth,
        b.cy * view.viewHeight,
        math.max(b.width * view.viewWidth, b.height * view.viewHeight) * 1.2,
      );

  /// Whether a person box's centre lies inside a pose region (same
  /// person).
  static bool _inside(PersonBox b, Roi r, FrameView view) {
    final x = b.cx * view.viewWidth, y = b.cy * view.viewHeight;
    return (x - r.cx).abs() <= r.size / 2 && (y - r.cy).abs() <= r.size / 2;
  }

  static List<double> _frameXy(List<double> landmarks, Roi roi, FrameView view) => [
        for (var i = 0; i < 33; i++) ...() {
          final (vx, vy) = roi.toFrame(landmarks[i * 5], landmarks[i * 5 + 1]);
          final (x, y) = view.toFrame(vx, vy);
          return [x, y];
        }(),
      ];

  /// Which clockwise quarter-turn shows people upright: on five frames
  /// spread across the clip, each turn's detected people are checked with
  /// the pose model (confident, and hips below shoulders). The pose model
  /// is reliable on upright people and unsure or wrong on lying ones, so
  /// the turn where it confidently sees upright people wins.
  Future<({int quarterTurns, bool sure})> _orientation(
    CvWorker worker,
    ClipSource clip, {
    CancellationToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
    final g = await _openGrabber(clip.path);
    if (g == null) {
      if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
      return (quarterTurns: 0, sure: false);
    }
    final scores = <int, double>{0: 0, 1: 0, 3: 0};
    try {
      for (var k = 0; k < 5; k++) {
        if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
        if (_disposed) throw StateError('PoseService disposed');
        final img = await g.frameAt(
          Duration(milliseconds: (clip.durationMs * (k + 0.5) / 5).round()),
          fps: clip.fps,
        );
        if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
        if (_disposed) throw StateError('PoseService disposed');
        if (img == null) continue;
        final frameScores = await worker.orientationFrame(img);
        if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
        if (_disposed) throw StateError('PoseService disposed');
        for (final q in scores.keys) {
          scores[q] = scores[q]! + (frameScores[q] ?? 0);
        }
      }
    } finally {
      await g.close();
    }
    assert(() {
      debugPrint('PoseService orientation ${clip.clipId}: $scores');
      return true;
    }());
    return chooseOrientation(scores);
  }
}
