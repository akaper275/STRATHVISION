import 'package:analysis_engine/analysis_engine.dart';
import 'package:test/test.dart';

void main() {
  final pack = AnalysisPack.fromJson({
    'pack_id': 'demo',
    'event_id': 'swing',
    'metric_schema_version': 'demo-1',
    'phases': ['setup', 'downswing', 'entry'],
    'critical_phases': ['downswing', 'entry'],
    'min_critical_pose_confidence': 0.6,
    'metrics': [
      {
        'key': 'entry_slope',
        'kind': 'implement_inclination',
        'phase': 'downswing',
        'unit': '°',
      },
      {
        'key': 'hinge_at_entry',
        'kind': 'joint_angle',
        'phase': 'entry',
        'unit': '°',
        'joints': ['neck', 'pelvis', 'left_knee'],
      },
      {
        'key': 'downswing_time',
        'kind': 'phase_duration',
        'phase': 'downswing',
        'unit': 's',
      },
    ],
    'attribute_metrics': {
      'Slope': ['entry_slope'],
      'Hinge': ['hinge_at_entry'],
      'Rhythm': ['downswing_time'],
    },
  });

  MetricVector vector({
    double pose = 0.85,
    double downswing = 0.7,
    double entry = 0.7,
    bool includeEntry = true,
  }) => MetricVector(
    clipId: 'c1',
    packId: 'demo',
    eventId: 'swing',
    metricSchemaVersion: 'demo-1',
    phases: {
      'setup': const PhaseSpan(startFrame: 0, endFrame: 9, confidence: 0.8),
      'downswing': PhaseSpan(
        startFrame: 10,
        endFrame: 19,
        confidence: downswing,
      ),
      if (includeEntry)
        'entry': PhaseSpan(startFrame: 20, endFrame: 29, confidence: entry),
    },
    metrics: const {
      'entry_slope': MetricValue(
        value: 45,
        confidence: 0.85,
        phase: 'downswing',
      ),
      'hinge_at_entry': MetricValue(
        value: 140,
        confidence: 0.85,
        phase: 'entry',
      ),
      'downswing_time': MetricValue(
        value: 0.3,
        confidence: 0.85,
        phase: 'downswing',
      ),
    },
    poseConfidenceSummary: pose,
    specialistResiduals: const {},
  );

  group('isUsableFootage', () {
    test('returns true when pose, implement, and critical phases pass', () {
      expect(
        isUsableFootage(vector(), pack, implementConfidence: 0.8),
        isTrue,
      );
    });

    test('returns false on low pose, low implement, or weak/missing phase', () {
      expect(
        isUsableFootage(vector(pose: 0.3), pack, implementConfidence: 0.8),
        isFalse,
      );
      expect(
        isUsableFootage(vector(), pack, implementConfidence: 0.2),
        isFalse,
      );
      expect(
        isUsableFootage(vector(downswing: 0.2), pack, implementConfidence: 0.8),
        isFalse,
      );
      expect(
        isUsableFootage(
          vector(includeEntry: false),
          pack,
          implementConfidence: 0.8,
        ),
        isFalse,
      );
    });
  });

  group('suggestPriorityAttribute', () {
    ComparisonResult result(List<RankedDelta> deltas) => ComparisonResult(
      resultId: 'r1',
      clipId: 'c1',
      profileId: 'p1',
      profileVersion: 1,
      overallScore: 0.6,
      rankedDeltas: deltas,
      metricsUsed: deltas.length,
      metricsMissing: const [],
      lowConfidencePhases: const [],
      nearestReferenceClipIds: const [],
      warnings: const [],
      appliedPatches: const [],
    );

    RankedDelta delta(String key, double dist, {double conf = 0.85}) =>
        RankedDelta(
          metricKey: key,
          userValue: 10,
          coachCenter: 10 - dist,
          coachSpread: 1,
          distanceSpreads: dist,
          contribution: 0.2,
          confidence: conf,
          phase: 'downswing',
          direction: 'higher',
        );

    test('picks the reliable attribute furthest from the coach', () {
      final r = result([
        delta('entry_slope', 1.2),
        delta('hinge_at_entry', 2.8),
        delta('downswing_time', 0.5),
      ]);
      expect(suggestPriorityAttribute(r, pack), 'Hinge');
    });

    test('skips attributes with low-confidence measurements', () {
      final r = result([
        delta('entry_slope', 1.2, conf: 0.85),
        delta('hinge_at_entry', 5.0, conf: 0.4),
        delta('downswing_time', 0.5, conf: 0.85),
      ]);
      expect(suggestPriorityAttribute(r, pack), 'Slope');
    });

    test('returns null when no attribute is reliably measured', () {
      final r = result([
        delta('entry_slope', 3.0, conf: 0.4),
        delta('hinge_at_entry', 2.0, conf: 0.4),
      ]);
      expect(suggestPriorityAttribute(r, pack), isNull);
    });

    test('breaks equal distance ties alphabetically', () {
      final r = result([
        delta('entry_slope', 2.0),
        delta('hinge_at_entry', 2.0),
      ]);
      expect(suggestPriorityAttribute(r, pack), 'Hinge');
    });
  });
}
