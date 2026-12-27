import 'package:analysis_engine/analysis_engine.dart';
import 'package:test/test.dart';

class _FixedPose implements PoseEstimator {
  const _FixedPose(this.track);
  final PoseTrack track;

  @override
  Future<PoseTrack> estimate(ClipSource clip) async => track;
}

class _FixedImplement implements ImplementTracker {
  const _FixedImplement(this.imp);
  final ImplementTrack imp;

  @override
  Future<ImplementTrack> track(ClipSource clip, PoseTrack pose) async => imp;
}

PoseFrame _poseFrame(int frame, {double yTip = 0.0, double conf = 0.9}) {
  final joints = {
    Joint.pelvis: const Vec3(0, 0, 0),
    Joint.spine: const Vec3(0, 0.25, 0),
    Joint.neck: const Vec3(0, 0.5, 0),
    Joint.head: const Vec3(0, 0.65, 0),
    Joint.leftShoulder: const Vec3(-0.18, 0.47, 0),
    Joint.leftElbow: const Vec3(-0.22, 0.2, 0.05),
    Joint.leftWrist: Vec3(-0.2, yTip, 0.15),
    Joint.rightShoulder: const Vec3(0.18, 0.47, 0),
    Joint.rightElbow: const Vec3(0.22, 0.2, 0.05),
    Joint.rightWrist: Vec3(0.2, yTip, 0.15),
    Joint.leftHip: const Vec3(-0.1, -0.02, 0),
    Joint.leftKnee: const Vec3(-0.11, -0.45, 0.04),
    Joint.leftAnkle: const Vec3(-0.11, -0.88, 0),
    Joint.rightHip: const Vec3(0.1, -0.02, 0),
    Joint.rightKnee: const Vec3(0.11, -0.45, 0.04),
    Joint.rightAnkle: const Vec3(0.11, -0.88, 0),
  };
  return PoseFrame(
    frame: frame,
    joints: joints,
    confidence: {for (final j in Joint.values) j: conf},
  );
}

void main() {
  group('honest AI disclosures', () {
    test('describeMetric discloses forearm/grip-proxy for implementInclination across aggregates', () {
      for (final agg in Aggregate.values) {
        final metric = MetricDef(
          key: 'incl',
          kind: MetricKind.implementInclination,
          phase: 'p1',
          unit: '°',
          aggregate: agg,
        );
        final text = describeMetric(metric, phaseLabel: (_) => 'Phase One');
        expect(text, contains('Phase One'));
        expect(text.toLowerCase(), contains('forearm'));
        expect(text.toLowerCase(), contains('grip'));
        expect(text.toLowerCase(), contains('not tracked directly'));
      }
    });

    test('PackEvent.provisional defaults to false, parses true, and validates type', () {
      Map<String, Object?> makePack({Object? provisional, bool includeProvisional = true}) => {
            'format_version': 1,
            'pack_id': 'test_pack',
            'name': 'Test Pack',
            'attributes': {
              'top': ['A'],
              'more': <String>[],
            },
            'events': [
              {
                'event_id': 'e1',
                'label': 'Event 1',
                if (includeProvisional) 'provisional': provisional,
                'metric_schema_version': 't-1',
                'phases': ['p1', 'p2'],
                'metrics': [
                  {'key': 'd', 'kind': 'phase_duration', 'phase': 'p1', 'unit': 's'},
                ],
              },
            ],
          };

      final omitted = PackDefinition.fromJson(makePack(includeProvisional: false));
      expect(omitted.events.single.provisional, isFalse);

      final flagged = PackDefinition.fromJson(makePack(provisional: true));
      expect(flagged.events.single.provisional, isTrue);

      expect(
        () => PackDefinition.fromJson(makePack(provisional: 'yes')),
        throwsA(isA<AnalysisError>()
            .having((e) => e.errorCode, 'code', 'SCHEMA_MISMATCH')
            .having(
              (e) => (e.details['problems'] as List).join('; '),
              'problems',
              contains('provisional must be a boolean'),
            )),
      );
    });

    test('ComparisonConfidence.isLowConfidenceScore flags low phases and deltas', () {
      const high = ComparisonResult(
        resultId: 'r1',
        clipId: 'c1',
        profileId: 'p1',
        profileVersion: 1,
        overallScore: 0.9,
        rankedDeltas: [
          RankedDelta(
            metricKey: 'm',
            userValue: 1,
            coachCenter: 1,
            coachSpread: 1,
            distanceSpreads: 0,
            contribution: 0,
            confidence: 0.85,
            phase: 'p1',
            direction: 'neutral',
          ),
        ],
        metricsUsed: 1,
        metricsMissing: [],
        lowConfidencePhases: [],
        nearestReferenceClipIds: [],
        warnings: [],
        appliedPatches: [],
      );
      expect(high.isLowConfidenceScore, isFalse);

      const lowPhase = ComparisonResult(
        resultId: 'r2',
        clipId: 'c1',
        profileId: 'p1',
        profileVersion: 1,
        overallScore: 0.9,
        rankedDeltas: [
          RankedDelta(
            metricKey: 'm',
            userValue: 1,
            coachCenter: 1,
            coachSpread: 1,
            distanceSpreads: 0,
            contribution: 0,
            confidence: 0.85,
            phase: 'p1',
            direction: 'neutral',
          ),
        ],
        metricsUsed: 1,
        metricsMissing: [],
        lowConfidencePhases: ['p1'],
        nearestReferenceClipIds: [],
        warnings: [],
        appliedPatches: [],
      );
      expect(lowPhase.isLowConfidenceScore, isTrue);

      const lowDelta = ComparisonResult(
        resultId: 'r3',
        clipId: 'c1',
        profileId: 'p1',
        profileVersion: 1,
        overallScore: 0.9,
        rankedDeltas: [
          RankedDelta(
            metricKey: 'm',
            userValue: 1,
            coachCenter: 1,
            coachSpread: 1,
            distanceSpreads: 0,
            contribution: 0,
            confidence: 0.4,
            phase: 'p1',
            direction: 'neutral',
          ),
        ],
        metricsUsed: 1,
        metricsMissing: [],
        lowConfidencePhases: [],
        nearestReferenceClipIds: [],
        warnings: [],
        appliedPatches: [],
      );
      expect(lowDelta.isLowConfidenceScore, isTrue);
    });
  });

  group('AnalysisDetail strokeDetails and implementDropouts', () {
    final pack = AnalysisPack.fromJson({
      'pack_id': 'p',
      'event_id': 'e',
      'metric_schema_version': 'v1',
      'phases': ['p1', 'p2'],
      'metrics': [
        {'key': 'incl', 'kind': 'implement_inclination', 'phase': 'p1', 'unit': '°'},
        {'key': 'dur', 'kind': 'phase_duration', 'phase': 'p2', 'unit': 's'},
      ],
      'min_phase_frames': 2,
    });

    test('downsampled tracks at 30fps (step 2) and 60fps (step 4) report zero dropouts', () async {
      for (final (fps, step, durationMs) in [(30.0, 2, 2000), (60.0, 4, 2000)]) {
        final clip = ClipSource(clipId: 'c', path: '/c', durationMs: durationMs, fps: fps);
        final frames = [for (var f = 0; f < clip.frameCount; f += step) _poseFrame(f)];
        final imp = ImplementTrack(frames: [
          for (var f = 0; f < clip.frameCount; f += step)
            ImplementFrame(
              frame: f,
              grip: const Vec3(0, 0, 0),
              tip: const Vec3(0.5, 0.5, 0),
              confidence: 0.9,
            ),
        ]);
        final detail = await AnalysisEngine(
          pack: pack,
          pose: _FixedPose(PoseTrack(fps: fps, frames: frames)),
          implement: _FixedImplement(imp),
        ).analyzeDetailed(clip);
        expect(detail.outcome, isA<AnalysisSuccess>());
        expect(detail.implementDropouts, isEmpty);
      }
    });

    test('flags low-confidence samples and inter-sample gaps', () async {
      const clip = ClipSource(clipId: 'c', path: '/c', durationMs: 2000, fps: 30); // 60 frames
      final sampleFrames = [0, 2, 4, 6, 8, 10, 12, 14, 30, 32, 34, 36, 38, 40, 56, 58];
      final poseFrames = [for (final f in sampleFrames) _poseFrame(f)];
      final impFrames = [
        for (final f in sampleFrames)
          ImplementFrame(
            frame: f,
            grip: const Vec3(0, 0, 0),
            tip: const Vec3(0.5, 0.5, 0),
            // frames 6, 8 low confidence; gap 15..29; gap 41..55
            confidence: (f == 6 || f == 8) ? 0.3 : 0.9,
          ),
      ];
      final detail = await AnalysisEngine(
        pack: pack,
        pose: _FixedPose(PoseTrack(fps: 30, frames: poseFrames)),
        implement: _FixedImplement(ImplementTrack(frames: impFrames)),
      ).analyzeDetailed(clip);

      expect(detail.outcome, isA<AnalysisSuccess>());
      expect(detail.implementDropouts, [
        (startFrame: 6, endFrame: 8),
        (startFrame: 15, endFrame: 29),
        (startFrame: 41, endFrame: 55),
      ]);
    });

    test('perStroke populates strokeDetails and implementDropouts on success and failure', () async {
      // Failure path: no strokes found in short/flat clip
      const emptyClip = ClipSource(clipId: 'c1', path: '/c1', durationMs: 1000, fps: 30);
      final flatPose = PoseTrack(
        fps: 30,
        frames: [for (var f = 0; f < 30; f += 2) _poseFrame(f)],
      );
      final flatImp = ImplementTrack(
        frames: [
          for (var f = 0; f < 30; f += 2)
            ImplementFrame(
              frame: f,
              grip: const Vec3(0, 0, 0),
              tip: const Vec3(0.5, 0.5, 0),
              confidence: f >= 10 && f <= 14 ? 0.2 : 0.9,
            ),
        ],
      );
      final failDetail = await AnalysisEngine(
        pack: pack,
        pose: _FixedPose(flatPose),
        implement: _FixedImplement(flatImp),
        perStroke: true,
      ).analyzeDetailed(emptyClip);

      expect(failDetail.outcome, isA<AnalysisFailure>());
      expect(failDetail.strokeDetails, isEmpty);
      expect(failDetail.implementDropouts, [(startFrame: 10, endFrame: 14)]);

      // Success path: StubPoseEstimator produces strokes
      const longClip = ClipSource(clipId: 'c2', path: '/c2', durationMs: 8000, fps: 30);
      final okDetail = await AnalysisEngine(
        pack: pack,
        pose: const StubPoseEstimator(styleSeed: 42),
        perStroke: true,
      ).analyzeDetailed(longClip);

      expect(okDetail.outcome, isA<AnalysisSuccess>());
      expect(okDetail.strokes, greaterThan(0));
      expect(okDetail.strokeDetails, hasLength(okDetail.strokes));
      expect(okDetail.implementDropouts, isEmpty);
    });
  });
}
