import 'dart:isolate';

import 'package:analysis_engine/analysis_engine.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../profiles/profile_package.dart';
import '../profiles/source_identity.dart';
import '../vision/athlete.dart';
import '../vision/athlete_choices.dart';
import '../vision/pose_math.dart';
import '../vision/pose_service.dart';
import '../workspace/workspace_controller.dart';

typedef AnalysisRunner = Future<AnalysisDetail> Function(
  ClipSource clip,
  List<SpecialistPatch> patches,
  Map<String, double> reference,
);

typedef CancellableAnalysisRunner = Future<AnalysisDetail> Function(
  ClipSource clip,
  List<SpecialistPatch> patches,
  Map<String, double> reference, {
  void Function(double progress)? onProgress,
  CancellationToken? cancel,
  void Function(int frame, List<double> xy, int width, int height)? onLandmarks,
});

AnalysisRunner visionRunner(
  AnalysisPack pack, {
  PoseService? poses,
  AthleteChoices? athletes,
}) => (clip, patches, reference) => visionCancellableRunner(
  pack,
  poses: poses,
  athletes: athletes,
)(clip, patches, reference);

CancellableAnalysisRunner visionCancellableRunner(
  AnalysisPack pack, {
  PoseService? poses,
  AthleteChoices? athletes,
}) => (
  clip,
  patches,
  reference, {
  onProgress,
  cancel,
  onLandmarks,
}) async {
  if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
  final sourceKey = await sourceHash(clip.path);
  if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
  final service = poses ?? PoseService.instance;
  final AthleteTrack found;
  if (cancel == null) {
    found = await service.trackAthlete(
      clip,
      onProgress: onProgress,
      // A path can be overwritten while keeping its duration and frame rate.
      // Cache by the current bytes, as training already does, not the filename.
      sourceKey: sourceKey,
      target: athletes?.targetFor(clip.clipId),
      onLandmarks: onLandmarks,
    );
  } else {
    found = await service.trackAthleteCancellable(
      clip,
      onProgress: onProgress,
      sourceKey: sourceKey,
      target: athletes?.targetFor(clip.clipId),
      onLandmarks: onLandmarks,
      cancel: cancel,
    );
  }
  if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
  athletes?.record(clip, found);
  return analyzeWithTrack(
    pack,
    clip,
    found.track,
    patches: patches,
    reference: reference,
  );
};
Future<AnalysisDetail> analyzeWithTrack(
  AnalysisPack pack,
  ClipSource clip,
  PoseTrack track, {
  List<SpecialistPatch> patches = const [],
  Map<String, double> reference = const {},
}) {
  if (track.frames.isEmpty) {
    return Future.value(
      AnalysisDetail(
        AnalysisFailure(
          AnalysisError(
            ErrorCode.lowPoseConfidence,
            'No person could be found in this clip.',
            {'pose_frames': 0},
          ),
        ),
        const {},
      ),
    );
  }
  return Isolate.run(
    () => AnalysisEngine(
      pack: pack,
      pose: PrecomputedPoseEstimator(track),
      implement: const GripImplementTracker(),
      phases: const EventPhaseDetector(),
      heads: applyPatches(headsFor(pack), patches),
      perStroke: true,
    ).analyzeDetailed(clip, reference: reference),
  );
}

/// Synthetic test runner; never a fallback for failed production inference.
AnalysisRunner isolateRunner(AnalysisPack pack) =>
    (clip, patches, reference) => Isolate.run(
      () => AnalysisEngine(
        pack: pack,
        heads: applyPatches(headsFor(pack), patches),
      ).analyzeDetailed(clip, reference: reference),
    );

class ProfileChoice {
  const ProfileChoice({
    required this.profileId,
    required this.version,
    required this.label,
    required this.path,
  });
  final String profileId, label, path;
  final int version;
  String get key => '$profileId@$version';
}

typedef ProfileChoices = Future<List<ProfileChoice>> Function();
typedef BundleLoader = Future<ProfileBundle> Function(String path);
typedef ResultSaver = Future<void> Function(ComparisonResult result);

class ClipAnalysis {
  const ClipAnalysis({
    required this.outcome,
    this.comparison,
    this.profileKey,
    this.focus,
    this.usable,
    this.strokes = 0,
    this.usableStrokes = 0,
    this.strokeDetails = const [],
    this.implementDropouts = const [],
  });
  final AnalysisOutcome outcome;
  final int strokes, usableStrokes;
  final List<StrokeDetail> strokeDetails;
  final List<({int startFrame, int endFrame})> implementDropouts;
  final ComparisonOutcome? comparison;
  final String? profileKey, focus;
  final bool? usable;
}

bool suggestHigherFrameRate(ClipAnalysis a, double fps) =>
    fps < 50 && a.strokes >= 3 && a.usableStrokes < 0.6 * a.strokes;

/// Optional analysis, independent of the video review controls.
class AnalysisController extends ChangeNotifier {
  AnalysisController({
    required this.workspace,
    required this.pack,
    required this.run,
    this.runCancellable,
    this.listProfiles,
    this.loadBundle = readProfileBundle,
    this.saveResult,
    this.metricLabel,
    this.phaseLabel,
    this.athletes,
    this.preferredProfileKey,
    this.restoreProfileSelection = false,
  }) {
    _lastActiveClipId = clipId;
    workspace.addListener(_onWorkspaceChanged);
  }
  final String? preferredProfileKey;
  final bool restoreProfileSelection;
  bool _selectionEstablished = false;
  String? _requestedKey;
  bool get profileSelectionEstablished =>
      _selectionEstablished || restoreProfileSelection;
  String? get requestedProfileKey =>
      _selectionEstablished ? _requestedKey : preferredProfileKey;
  String? get missingProfileKey =>
      requestedProfileKey != null &&
          _loadedChoices &&
          !_choices.any((c) => c.key == requestedProfileKey)
      ? requestedProfileKey
      : null;
  void openPanel() {
    _open = true;
    _notify();
  }

  final WorkspaceController workspace;
  final AnalysisPack pack;
  final AnalysisRunner run;
  final CancellableAnalysisRunner? runCancellable;
  final ProfileChoices? listProfiles;
  final BundleLoader loadBundle;
  final ResultSaver? saveResult;
  final String Function(String key)? metricLabel;
  final String Function(String id)? phaseLabel;
  final AthleteChoices? athletes;
  static const _uuid = Uuid();
  final Map<String, ClipAnalysis> _results = {};
  final Map<String, double> _fps = {};
  final Set<String> _running = {};
  final Map<String, double?> _clipProgress = {};
  final Map<String, CancellationToken> _tokens = {};
  final Map<String, int> _runEpoch = {};
  final Map<String, List<PoseLandmarkFrame>> _landmarks = {};
  final ValueNotifier<double?> _progress = ValueNotifier<double?>(null);
  final Map<String, ProfileBundle> _bundles = {};
  List<ProfileChoice> _choices = const [];
  ProfileChoice? _selected;
  AnalysisError? _profileError;
  String? _lastActiveClipId;
  bool _open = false,
      _loadedChoices = false,
      _disposed = false,
      _showPoseOverlay = false;

  bool get panelOpen => _open;
  List<ProfileChoice> get choices => _choices;
  ProfileChoice? get selectedProfile => _selected;
  AnalysisError? get profileError => _profileError;
  ValueListenable<double?> get progress => _progress;
  bool get showPoseOverlay => _showPoseOverlay;
  String? get clipId => workspace.clipOn(workspace.activeStage)?.clipId;

  ClipAnalysis? analysisFor(String? clipId) =>
      clipId == null ? null : _results[clipId];

  ClipAnalysis? get analysis {
    final cached = _results[clipId];
    return cached?.profileKey == _selected?.key ? cached : null;
  }

  List<PoseLandmarkFrame> landmarksFor(String clipId) =>
      _landmarks[clipId] ?? const [];

  void togglePoseOverlay() {
    _showPoseOverlay = !_showPoseOverlay;
    _notify();
  }

  void setPoseOverlay(bool value) {
    if (_showPoseOverlay == value) return;
    _showPoseOverlay = value;
    _notify();
  }

  void recordLandmarks(String clipId, List<PoseLandmarkFrame> frames) {
    _landmarks[clipId] = List.unmodifiable(frames);
    _notify();
  }

  AnalysisOutcome? get result => analysis?.outcome;
  ComparisonOutcome? get comparison => analysis?.comparison;
  bool get running => clipId != null && _running.contains(clipId);
  double get fps => fpsFor(clipId);
  double fpsFor(String? clipId) => clipId == null ? 30 : (_fps[clipId] ?? 30);

  void _onWorkspaceChanged() {
    if (_disposed) return;
    final active = clipId;
    final nextProgress =
        active != null && _running.contains(active) ? _clipProgress[active] : null;
    if (_progress.value != nextProgress) {
      _progress.value = nextProgress;
    }
    if (active != _lastActiveClipId) {
      _lastActiveClipId = active;
      _notify();
    }
  }

  Future<void> chooseAthlete(AthleteTarget? target) async {
    final id = clipId;
    if (id == null) return;
    await workspace.setAthlete(id, target?.toJson());
    await analyze();
  }

  void closePanel() {
    _open = false;
    _notify();
  }

  void cancel([String? targetClipId]) {
    final id = targetClipId ?? clipId;
    if (id == null) return;
    _runEpoch[id] = (_runEpoch[id] ?? 0) + 1;
    _tokens.remove(id)?.cancel();
    _running.remove(id);
    _clipProgress.remove(id);
    if (id == clipId) {
      _progress.value = null;
    }
    _notify();
  }

  void cancelAll() {
    final ids = {..._running, ..._tokens.keys};
    for (final id in ids) {
      _runEpoch[id] = (_runEpoch[id] ?? 0) + 1;
      _tokens.remove(id)?.cancel();
    }
    _running.clear();
    _clipProgress.clear();
    _progress.value = null;
    _notify();
  }

  /// A new review may default to newest; a restored review never silently upgrades.
  Future<void> refreshProfiles() async {
    final list = listProfiles;
    if (list == null) return;
    _choices = await list();
    _loadedChoices = true;
    if (profileSelectionEstablished) {
      _selected = _choices
          .where((c) => c.key == requestedProfileKey)
          .firstOrNull;
    } else {
      _selected = _choices.firstOrNull;
      _requestedKey = _selected?.key;
      // With no compatible profile there was no choice to pin; a profile
      // installed later may still become this review's default.
      _selectionEstablished = _selected != null;
    }
    _notify();
  }

  Future<void> selectProfile(ProfileChoice? choice) async {
    final activeId = clipId;
    final wasRunning = activeId != null && _running.contains(activeId);
    final hadResult = activeId != null && _results.containsKey(activeId);
    if (wasRunning) {
      cancel(activeId);
    }
    _selected = choice;
    _requestedKey = choice?.key;
    _selectionEstablished = true;
    _profileError = null;
    _notify();
    if (hadResult || wasRunning) await analyze();
  }

  Future<void> analyze() async {
    final stage = workspace.activeStage;
    final clip = workspace.clipOn(stage);
    if (clip == null) return;
    _open = true;
    if (_running.contains(clip.clipId)) return _notify();
    final epoch = (_runEpoch[clip.clipId] ?? 0) + 1;
    _runEpoch[clip.clipId] = epoch;
    final token = CancellationToken();
    _tokens[clip.clipId] = token;
    _running.add(clip.clipId);
    _clipProgress[clip.clipId] = null;
    if (clip.clipId == clipId) {
      _progress.value = null;
    }
    _notify();
    var step = 'Preparing analysis';
    bool isStale() =>
        _disposed || token.isCancelled || _runEpoch[clip.clipId] != epoch;
    try {
      final player = workspace.player(stage);
      if (!player.hasMedia || player.duration <= Duration.zero) {
        throw AnalysisError(
          ErrorCode.analysisUnavailable,
          'This video is unavailable. Add the clip again before analyzing.',
        );
      }
      step = 'Loading profiles';
      if (!_loadedChoices) await refreshProfiles();
      if (isStale()) return;
      if (missingProfileKey != null) {
        _profileError = AnalysisError(
          ErrorCode.profileNotReady,
          'The saved profile version is unavailable. Select a profile or choose measurements only.',
          {},
        );
        return;
      }
      final choice = _selected;
      ProfileBundle? bundle;
      var patches = PatchSet.empty;
      _profileError = null;
      if (choice != null) {
        try {
          bundle = _bundles[choice.key] ??= await loadBundle(choice.path);
          if (isStale()) return;
          patches = loadPatches(bundle.patchFiles, headsFor(pack));
        } on AnalysisError catch (e) {
          _profileError = e;
        }
      }
      step = 'Reading video information';
      final fps = await player.frameRate();
      if (isStale()) return;
      final source = ClipSource(
        clipId: clip.clipId,
        path: clip.path,
        durationMs: player.duration.inMilliseconds,
        fps: fps,
      );
      final reference = bundle == null
          ? const <String, double>{}
          : {
              for (final e in bundle.profile.metrics.entries)
                e.key: e.value.center,
            };
      step = 'Running on-device analysis';
      final collectedLandmarks = <PoseLandmarkFrame>[];
      final detail = runCancellable != null
          ? await runCancellable!(
              source,
              patches.applied,
              reference,
              cancel: token,
              onProgress: (p) {
                if (isStale()) return;
                _clipProgress[clip.clipId] = p;
                if (clipId == clip.clipId) {
                  _progress.value = p;
                }
              },
              onLandmarks: (frame, xy, width, height) {
                if (isStale()) return;
                collectedLandmarks.add(
                  PoseLandmarkFrame(
                    frame: frame,
                    xy: xy,
                    width: width,
                    height: height,
                  ),
                );
              },
            )
          : await run(source, patches.applied, reference);
      if (isStale()) return;
      if (collectedLandmarks.isNotEmpty) {
        _landmarks[clip.clipId] = List.unmodifiable(collectedLandmarks);
      } else {
        _landmarks.remove(clip.clipId);
      }
      final outcome = detail.outcome;
      ComparisonOutcome? comparison;
      String? focus;
      bool? usable;
      if (outcome is AnalysisSuccess && bundle != null) {
        usable = isUsableFootage(
          outcome.vector,
          pack,
          implementConfidence: detail.implementConfidence,
        );
        comparison = compare(
          vector: outcome.vector,
          profile: bundle.profile,
          resultId: _uuid.v4(),
          appliedPatches: patches.appliedNames,
          rejectedPatches: [
            for (final e in patches.rejected) '${e.details['file']}',
          ],
          metricLabel: metricLabel,
          phaseLabel: phaseLabel,
          extraWarnings: [
            if (usable == false) 'This clip is below the usable threshold.',
          ],
        );
        if (comparison is ComparisonSuccess) {
          focus = suggestPriorityAttribute(comparison.result, pack);
          step = 'Saving the comparison';
          await saveResult?.call(comparison.result);
          if (isStale()) return;
        }
      }
      _results[clip.clipId] = ClipAnalysis(
        outcome: outcome,
        comparison: comparison,
        profileKey: choice?.key,
        focus: focus,
        usable: usable,
        strokes: detail.strokes,
        usableStrokes: detail.usableStrokes,
        strokeDetails: detail.strokeDetails,
        implementDropouts: detail.implementDropouts,
      );
      _fps[clip.clipId] = fps;
    } on AnalysisCancelledException {
      // Cancelled cleanly; keep any previous analysis result intact.
    } catch (error) {
      if (isStale()) return;
      // Native setup can fail before an engine outcome exists. Keep that
      // failure inside the analysis panel, including direct rerun callbacks,
      // instead of leaving stale measurements or an empty "not analyzed" view.
      _results[clip.clipId] = ClipAnalysis(
        outcome: AnalysisFailure(
          error is AnalysisError
              ? error
              : AnalysisError(
                  ErrorCode.analysisUnavailable,
                  'Analysis could not finish. Try again.',
                  {'step': step, 'reason': error.toString()},
                ),
        ),
        profileKey: _selected?.key,
      );
    } finally {
      if (!_disposed && _runEpoch[clip.clipId] == epoch) {
        _tokens.remove(clip.clipId);
        _running.remove(clip.clipId);
        _clipProgress.remove(clip.clipId);
        if (clip.clipId == clipId) {
          _progress.value = null;
        }
        _notify();
      }
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final token in _tokens.values) {
      token.cancel();
    }
    _tokens.clear();
    _running.clear();
    _clipProgress.clear();
    workspace.removeListener(_onWorkspaceChanged);
    _progress.dispose();
    super.dispose();
  }
}
