import 'dart:convert';

import 'package:analysis_engine/analysis_engine.dart';

import '../data/database.dart';
import 'athlete.dart';
import 'pose_service.dart';

typedef TrainingTrackLoader = Future<AthleteTrack> Function(ClipSource clip);

/// Raised when tracking could not uniquely identify the athlete or clip
/// orientation, carrying the clip and partial track so the UI can open the
/// athlete picker inline without losing staged clips.
class AthleteChoiceRequiredError extends AnalysisError {
  AthleteChoiceRequiredError(this.clip, this.found, String message)
      : super(ErrorCode.lowPoseConfidence, message);

  final ClipSource clip;
  final AthleteTrack found;
}

/// Reuse explicit choices made in a review; never silently choose between
/// conflicting reviews of the same file. An inline [overrideTarget] takes
/// precedence over saved review choices.
TrainingTrackLoader reviewedTrainingTrack(
  AppDatabase db, {
  AthleteTarget? Function(ClipSource clip)? overrideTarget,
}) => (clip) async {
  final override = overrideTarget?.call(clip);
  if (override != null) {
    return PoseService.instance.trackAthlete(
      clip,
      sourceKey: clip.clipId,
      target: override,
    );
  }
  final choices = <String, AthleteTarget>{};
  for (final project in await db.allProjects()) {
    for (final c in project.clips) {
      if (c.path == clip.path && c.athlete != null) {
        final target = AthleteTarget.fromJson(c.athlete!);
        choices[jsonEncode(target.toJson())] = target;
      }
    }
  }
  if (choices.length > 1) {
    throw AnalysisError(
      ErrorCode.lowPoseConfidence,
      'Reviews disagree about the athlete. Keep one selection, then retry.',
    );
  }
  return PoseService.instance.trackAthlete(
    clip,
    sourceKey: clip.clipId,
    target: choices.values.firstOrNull,
  );
};

Future<PoseTrack> trainingTrack(
  ClipSource clip, {
  TrainingTrackLoader? load,
}) async {
  final found =
      await (load ??
          (c) =>
              PoseService.instance.trackAthlete(c, sourceKey: c.clipId))(clip);
  if (found.ambiguous || !found.orientationSure || found.target == null) {
    throw AthleteChoiceRequiredError(
      clip,
      found,
      'Choose the athlete in this clip, then retry.',
    );
  }
  if (found.track.frames.isEmpty) {
    throw AnalysisError(
      ErrorCode.lowPoseConfidence,
      'No person could be found in this clip.',
    );
  }
  return found.track;
}
