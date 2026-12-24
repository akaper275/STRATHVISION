import 'compare.dart';
import 'contracts.dart';
import 'pack.dart';

/// Deterministic, pack-driven clip usability check.
///
/// A clip is usable when overall pose confidence meets the pack's critical
/// pose bar, implement confidence meets [minImplementConfidence], and every
/// critical phase in [pack] was detected at or above [minPhaseConfidence].
bool isUsableFootage(
  MetricVector vector,
  AnalysisPack pack, {
  required double implementConfidence,
  double minImplementConfidence = 0.5,
  double minPhaseConfidence = 0.4,
}) {
  if (vector.poseConfidenceSummary < pack.minCriticalPoseConfidence) {
    return false;
  }
  if (implementConfidence < minImplementConfidence) {
    return false;
  }
  for (final phase in pack.criticalPhases) {
    final span = vector.phases[phase];
    if (span == null || span.confidence < minPhaseConfidence) {
      return false;
    }
  }
  return true;
}

/// Deterministic focus suggestion from a comparison result.
///
/// Scores each attribute in [pack.attributeMetrics] by the mean distance (in
/// coach spreads) of its constituent metrics, returning the highest-scoring
/// attribute (alphabetical tie-break). Returns null if no attribute has all
/// of its metrics measured reliably (`confidence >= lowConfidence`).
String? suggestPriorityAttribute(
  ComparisonResult comparison,
  AnalysisPack pack,
) {
  final byKey = {for (final d in comparison.rankedDeltas) d.metricKey: d};
  String? bestAttr;
  var bestScore = -1.0;

  final attrs = pack.attributeMetrics.keys.toList()..sort();
  for (final attr in attrs) {
    final keys = pack.attributeMetrics[attr]!;
    if (keys.isEmpty) continue;
    var sum = 0.0;
    var allReliable = true;
    for (final k in keys) {
      final delta = byKey[k];
      if (delta == null || delta.confidence < lowConfidence) {
        allReliable = false;
        break;
      }
      sum += delta.distanceSpreads;
    }
    if (!allReliable) continue;
    final meanDist = sum / keys.length;
    if (meanDist > bestScore) {
      bestScore = meanDist;
      bestAttr = attr;
    }
  }
  return bestAttr;
}
