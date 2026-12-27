import 'dart:async';
import 'dart:convert';

import 'package:analysis_engine/analysis_engine.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:strathvision/analysis/analysis_controller.dart';
import 'package:strathvision/data/database.dart';
import 'package:strathvision/main.dart';
import 'package:strathvision/packs/placeholder_pack.dart';
import 'package:strathvision/profiles/profile_package.dart';
import 'package:strathvision/screens/analysis_panel.dart';
import 'package:strathvision/vision/pose_service.dart';
import 'package:strathvision/workspace/project.dart';
import 'package:strathvision/workspace/workspace_controller.dart';

import 'support/fake_stage_player.dart';

class _MemStore implements ProjectStore {
  @override
  Future<void> saveProject(Project project) async {}
}

class _FpsPlayer extends FakeStagePlayer {
  _FpsPlayer(this._fps);
  final double _fps;
  @override
  Future<double> frameRate() async => _fps;
}

/// Inspect all measurement rows, including those below the readable viewport.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDatabase db;
  late List<FakeStagePlayer> players;
  late List<String> clipQueue;
  late List<ClipSource> requests;
  late List<Map<String, Object?>> outputs;
  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    players = [];
    clipQueue = [];
    requests = [];
    outputs = [];
  });
  tearDown(() => db.close());

  AnalysisRunner recording(AnalysisEngine engine) => (clip, patches, reference) async {
    requests.add(clip);
    final detail = await engine.analyzeDetailed(clip);
    outputs.add(jsonDecode(jsonEncode(detail.outcome.toJson())) as Map<String, Object?>);
    return detail;
  };
  Future<void> unmountApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  }
  Future<void> pumpApp(WidgetTester tester, AnalysisRunner runner,
      {Size size = const Size(1600, 1000)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(() => unmountApp(tester));
    await tester.runAsync(() => db.setSetting(AppDatabase.activeEventKey, placeholderPack.key));
    await tester.pumpWidget(StrathvisionApp(
      db: db,
      packs: [placeholderDefinition],
      sourceSignature: (path) async => 'test:$path',
      pickClip: () async => clipQueue.isEmpty ? null : clipQueue.removeAt(0),
      playerFactory: () {
        final player = FakeStagePlayer();
        players.add(player);
        return player;
      },
      analysisRunner: runner,
    ));
    await tester.pumpAndSettle();
  }
  Future<void> tap(WidgetTester tester, String key) async {
    await tester.ensureVisible(find.byKey(Key(key)));
    await tester.tap(find.byKey(Key(key)));
    await tester.pumpAndSettle();
  }
  Future<void> inspectRow(WidgetTester tester, String key) async {
    final scrollable = find.descendant(
      of: find.byKey(const Key('analysis-panel')),
      matching: find.byType(Scrollable),
    ).first;
    await tester.scrollUntilVisible(find.byKey(Key(key)), 120, scrollable: scrollable);
    await tester.pumpAndSettle();
    expect(find.byKey(Key(key)), findsOneWidget);
  }

  final pack = placeholderPack.analysisPack;
  testWidgets('Analyze shows a valid Metric Vector for the active clip', (tester) async {
    await pumpApp(tester, recording(AnalysisEngine(pack: pack)));
    expect(find.byKey(const Key('analyze')), findsNothing);
    clipQueue.add('/clips/session.mp4');
    await tap(tester, 'open-workspace');
    await tap(tester, 'analyze');
    expect(requests.single.durationMs, 20000);
    expect(requests.single.fps, 30);
    expect(requests.single.path, '/clips/session.mp4');
    final json = outputs.single;
    expect(validateMetricVector(json), isEmpty);
    expect(json['specialist_residuals'], contains('slope_residual'));
    expect(find.byKey(const Key('analysis-panel')), findsOneWidget);
    expect(find.byKey(const Key('analysis-observation')), findsOneWidget);
    await tap(tester, 'analysis-evidence');
    for (final key in (json['metrics'] as Map).keys) {
      await inspectRow(tester, 'metric-$key');
    }
    expect(find.byKey(const Key('residual-slope_residual')), findsNothing);
    await inspectRow(tester, 'technical-details');
    await tap(tester, 'technical-details');
    await inspectRow(tester, 'residual-slope_residual');
    await tap(tester, 'step-forward');
    expect(players[0].position, FakeStagePlayer.frame);
    await tap(tester, 'analysis-close');
    expect(find.byKey(const Key('analysis-panel')), findsNothing);
    await unmountApp(tester);
  });
  testWidgets('failure shows the Error Contract and review keeps working', (tester) async {
    await pumpApp(tester, recording(AnalysisEngine(
      pack: pack, pose: const StubPoseEstimator(confidence: 0.2),
    )));
    clipQueue.add('/clips/dark.mp4');
    await tap(tester, 'open-workspace');
    await tap(tester, 'analyze');
    expect(validateAnalysisError(outputs.single), isEmpty);
    expect(outputs.single['error_code'], 'LOW_POSE_CONFIDENCE');
    expect(find.byKey(const Key('analysis-error')), findsOneWidget);
    expect(find.text('LOW_POSE_CONFIDENCE'), findsOneWidget);
    expect(find.text('Review tools keep working without analysis.'), findsOneWidget);
    await tap(tester, 'step-forward');
    expect(players[0].position, FakeStagePlayer.frame);
    await unmountApp(tester);
  });
  testWidgets('narrow observation preserves both clips and their playheads', (tester) async {
    await pumpApp(tester, recording(AnalysisEngine(pack: pack)), size: const Size(420, 900));
    clipQueue.addAll(['/clips/session.mp4', '/clips/reference.mp4']);
    await tap(tester, 'open-workspace');
    await tap(tester, 'load-B');
    players[0].jumpTo(const Duration(seconds: 3));
    players[1].jumpTo(const Duration(seconds: 5));
    await tap(tester, 'analyze');
    final panel = tester.getRect(find.byKey(const Key('analysis-panel')));
    final reference = tester.getRect(find.byKey(const Key('stage-A')));
    final subject = tester.getRect(find.byKey(const Key('stage-B')));
    expect(panel.overlaps(reference), isFalse);
    expect(panel.overlaps(subject), isFalse);
    expect(reference.bottom, lessThan(subject.top));
    expect(reference.height + subject.height, greaterThan(panel.height));
    expect(find.byKey(const Key('analysis-observation')), findsOneWidget);
    await tap(tester, 'analysis-close');
    expect(find.byKey(const Key('stage-A')), findsOneWidget);
    expect(find.byKey(const Key('stage-B')), findsOneWidget);
    expect(players[0].position, const Duration(seconds: 3));
    expect(players[1].position, const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
    await unmountApp(tester);
  });
  testWidgets('native startup failure stays visible and can be retried on phone', (tester) async {
    var attempts = 0;
    await pumpApp(tester, (clip, patches, reference) async {
      if (++attempts == 1) {
        throw ArgumentError('Failed to lookup symbol OrtGetApiBase');
      }
      return AnalysisEngine(pack: pack).analyzeDetailed(clip);
    }, size: const Size(420, 900));
    clipQueue.add('/clips/session.mp4');
    await tap(tester, 'open-workspace');
    await tap(tester, 'analyze');
    expect(find.byKey(const Key('analysis-error')), findsOneWidget);
    expect(find.text('ANALYSIS_UNAVAILABLE'), findsOneWidget);
    expect(find.text('Not analyzed yet'), findsNothing);
    expect(find.byKey(const Key('analysis-rerun')), findsOneWidget);
    await tap(tester, 'analysis-rerun');
    expect(attempts, 2);
    expect(find.byKey(const Key('analysis-error')), findsNothing);
    expect(find.byKey(const Key('analysis-observation')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await unmountApp(tester);
  });
  testWidgets('failed rerun replaces stale measurements and keeps review usable', (tester) async {
    var attempts = 0;
    await pumpApp(tester, (clip, patches, reference) async {
      if (++attempts > 1) throw StateError('Native inference failed');
      return AnalysisEngine(pack: pack).analyzeDetailed(clip);
    });
    clipQueue.add('/clips/session.mp4');
    await tap(tester, 'open-workspace');
    await tap(tester, 'analyze');
    expect(find.byKey(const Key('analysis-observation')), findsOneWidget);
    await tap(tester, 'analysis-rerun');
    expect(find.byKey(const Key('analysis-error')), findsOneWidget);
    expect(find.byKey(const Key('analysis-metrics')), findsNothing);
    expect(tester.takeException(), isNull);
    await tap(tester, 'step-forward');
    expect(players[0].position, FakeStagePlayer.frame);
    await unmountApp(tester);
  });
  testWidgets('unavailable restored video is rejected before native analysis', (tester) async {
    await pumpApp(tester, recording(AnalysisEngine(pack: pack)));
    clipQueue.add('/clips/session.mp4');
    await tap(tester, 'open-workspace');
    await players[0].close();
    await tester.pumpAndSettle();
    await tap(tester, 'analyze');
    expect(requests, isEmpty);
    expect(find.text('This video is unavailable. Add the clip again before analyzing.'), findsOneWidget);
    expect(find.byKey(const Key('analysis-rerun')), findsOneWidget);
    await unmountApp(tester);
  });
  testWidgets('Analyze refreshes previously displayed measurements', (tester) async {
    var attempts = 0;
    await pumpApp(tester, (clip, patches, reference) async {
      if (++attempts > 1) throw StateError('The replacement footage cannot be analyzed');
      return AnalysisEngine(pack: pack).analyzeDetailed(clip);
    });
    clipQueue.add('/clips/session.mp4');
    await tap(tester, 'open-workspace');
    await tap(tester, 'analyze');
    await tap(tester, 'analysis-close');
    expect(find.byTooltip('Analyze again'), findsOneWidget);
    await tap(tester, 'analyze');
    expect(attempts, 2, reason: 'Analyze must not silently reopen old measurements.');
    expect(find.byKey(const Key('analysis-error')), findsOneWidget);
    expect(find.byKey(const Key('analysis-metrics')), findsNothing);
    await unmountApp(tester);
  });
  testWidgets('results follow the active stage', (tester) async {
    await pumpApp(tester, recording(AnalysisEngine(pack: pack)));
    clipQueue.addAll(['/clips/a.mp4', '/clips/b.mp4']);
    await tap(tester, 'open-workspace');
    await tap(tester, 'analyze');
    await tap(tester, 'load-B');
    expect(find.text('Not analyzed yet'), findsOneWidget);
    await tap(tester, 'analyze');
    expect(requests.map((r) => r.path), ['/clips/a.mp4', '/clips/b.mp4']);
    expect(requests[0].clipId, isNot(requests[1].clipId));
    await unmountApp(tester);
  });
  test('isolate runner returns a valid Metric Vector', () async {
    final out = await isolateRunner(pack)(
      const ClipSource(clipId: 'c1', path: '/clips/a.mp4', durationMs: 8000, fps: 25),
      const [], const {},
    );
    expect(out.outcome, isA<AnalysisSuccess>());
    expect(validateMetricVector(out.outcome.toJson()), isEmpty);
    expect(out.features, hasLength(featureWidth));
  });
  test('placeholder pack analysis section is valid and domain-neutral', () {
    expect(pack.phases, hasLength(3));
    expect(pack.metrics, hasLength(4));
    for (final metric in pack.metrics) {
      expect(placeholderPack.metricLabel(metric.key), isNot(metric.key));
    }
  });

  testWidgets('cancellable runner reports per-stage progress, landmarks, and cancels cleanly', (tester) async {
    final a = FakeStagePlayer();
    final b = FakeStagePlayer();
    final ws = WorkspaceController(
      project: const Project(projectId: 'p', name: 'Review'),
      store: _MemStore(),
      playerA: a,
      playerB: b,
    );
    await ws.loadClip(Stage.a, '/clips/a.mp4');
    await ws.loadClip(Stage.b, '/clips/b.mp4');
    ws.setActiveStage(Stage.a);

    final completers = <String, Completer<AnalysisDetail>>{};
    final tokens = <String, CancellationToken>{};
    final analysis = AnalysisController(
      workspace: ws,
      pack: pack,
      run: (clip, _, _) => AnalysisEngine(pack: pack).analyzeDetailed(clip),
      runCancellable: (clip, patches, reference, {onProgress, cancel, onLandmarks}) async {
        tokens[clip.clipId] = cancel!;
        onProgress?.call(0.42);
        onLandmarks?.call(10, List<double>.filled(66, 12.0), 640, 480);
        final c = completers[clip.clipId] = Completer<AnalysisDetail>();
        return c.future;
      },
    );
    addTearDown(() async {
      analysis.dispose();
      ws.dispose();
      await a.dispose();
      await b.dispose();
    });

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ListenableBuilder(
          listenable: analysis,
          builder: (_, _) => AnalysisPanel(analysis: analysis, pack: placeholderPack),
        ),
      ),
    ));

    unawaited(analysis.analyze());
    await tester.pump();
    expect(analysis.running, isTrue);
    expect(analysis.progress.value, closeTo(0.42, 1e-6));
    expect(find.byKey(const Key('analysis-cancel')), findsOneWidget);
    expect(find.text('Tracking the body… 42%'), findsOneWidget);

    // Switching stage updates progress to the active stage's progress (null here).
    ws.setActiveStage(Stage.b);
    await tester.pump();
    expect(analysis.progress.value, isNull);
    expect(analysis.running, isFalse);

    // Switching back restores stage A's progress and cancel button.
    ws.setActiveStage(Stage.a);
    await tester.pump();
    expect(analysis.progress.value, closeTo(0.42, 1e-6));
    expect(find.byKey(const Key('analysis-cancel')), findsOneWidget);

    // Cancel via UI button aborts cleanly.
    await tester.tap(find.byKey(const Key('analysis-cancel')));
    await tester.pump();
    final clipAId = ws.clipOn(Stage.a)!.clipId;
    expect(tokens[clipAId]!.isCancelled, isTrue);
    expect(analysis.running, isFalse);
    expect(analysis.progress.value, isNull);

    // Late resolution of the cancelled run is ignored.
    completers[clipAId]!.complete(await AnalysisEngine(pack: pack).analyzeDetailed(
      ClipSource(clipId: clipAId, path: '/clips/a.mp4', durationMs: 6000, fps: 30),
    ));
    await tester.pump();
    expect(analysis.result, isNull);

    // Fresh run completes and stores landmarks + toggleable overlay.
    unawaited(analysis.analyze());
    await tester.pump();
    completers[clipAId]!.complete(await AnalysisEngine(pack: pack).analyzeDetailed(
      ClipSource(clipId: clipAId, path: '/clips/a.mp4', durationMs: 6000, fps: 30),
    ));
    await tester.pumpAndSettle();
    expect(analysis.landmarksFor(clipAId), hasLength(1));
    expect(analysis.showPoseOverlay, isFalse);
    expect(find.byKey(const Key('toggle-pose-overlay')), findsOneWidget);
    await tester.tap(find.byKey(const Key('toggle-pose-overlay')));
    await tester.pump();
    expect(analysis.showPoseOverlay, isTrue);
    expect(analysis.analysisFor(clipAId), isNotNull);
    expect(analysis.fpsFor(clipAId), 30);
    expect(analysis.fpsFor(null), 30);

    await unmountApp(tester);
  });

  test('fpsFor returns each clip recorded fps independently of activeStage', () async {
    final a = _FpsPlayer(60);
    final b = _FpsPlayer(24);
    final ws = WorkspaceController(
      project: const Project(projectId: 'p', name: 'Review'),
      store: _MemStore(),
      playerA: a,
      playerB: b,
    );
    await ws.loadClip(Stage.a, '/clips/a60.mp4');
    await ws.loadClip(Stage.b, '/clips/b24.mp4');

    final analysis = AnalysisController(
      workspace: ws,
      pack: pack,
      run: (clip, _, _) => AnalysisEngine(pack: pack).analyzeDetailed(clip),
    );
    addTearDown(() async {
      analysis.dispose();
      ws.dispose();
      await a.dispose();
      await b.dispose();
    });

    ws.setActiveStage(Stage.a);
    await analysis.analyze();
    ws.setActiveStage(Stage.b);
    await analysis.analyze();

    final clipAId = ws.clipOn(Stage.a)!.clipId;
    final clipBId = ws.clipOn(Stage.b)!.clipId;
    expect(analysis.fpsFor(clipAId), 60);
    expect(analysis.fpsFor(clipBId), 24);
    expect(analysis.fps, 24);
    ws.setActiveStage(Stage.a);
    expect(analysis.fps, 60);
    expect(analysis.fpsFor(clipBId), 24);
  });

  testWidgets('profile-issue-banner surfaces missingProfileKey in contextual observation mode', (tester) async {
    final a = FakeStagePlayer();
    final b = FakeStagePlayer();
    final ws = WorkspaceController(
      project: const Project(projectId: 'p', name: 'Review'),
      store: _MemStore(),
      playerA: a,
      playerB: b,
    );
    await ws.loadClip(Stage.a, '/clips/a.mp4');
    var runs = 0;
    const newer = ProfileChoice(profileId: 'coach', version: 2, label: 'Coach · v2', path: '/v2');
    final analysis = AnalysisController(
      workspace: ws,
      pack: pack,
      run: (clip, _, _) async {
        runs++;
        return AnalysisEngine(pack: pack).analyzeDetailed(clip);
      },
      listProfiles: () async => [newer],
      preferredProfileKey: 'coach@1',
      restoreProfileSelection: true,
    );
    addTearDown(() async {
      analysis.dispose();
      ws.dispose();
      await a.dispose();
      await b.dispose();
    });

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ListenableBuilder(
          listenable: analysis,
          builder: (_, _) => AnalysisPanel(
            analysis: analysis,
            pack: placeholderPack,
            contextual: true,
          ),
        ),
      ),
    ));

    await tester.runAsync(analysis.analyze);
    await tester.pumpAndSettle();
    expect(runs, 0);
    expect(find.byKey(const Key('profile-issue-banner')), findsOneWidget);
    expect(find.byKey(const Key('measure-without-profile')), findsOneWidget);
    expect(find.byKey(const Key('choose-other-profile')), findsOneWidget);

    await tester.tap(find.byKey(const Key('measure-without-profile')));
    await tester.pumpAndSettle();
    expect(runs, 1);
    expect(find.byKey(const Key('profile-issue-banner')), findsNothing);
    expect(find.byKey(const Key('analysis-observation')), findsOneWidget);

    await unmountApp(tester);
  });

  testWidgets('observation shows phase tabs, stroke stepper, style chip, and provisional badge', (tester) async {
    final a = FakeStagePlayer();
    final b = FakeStagePlayer();
    final ws = WorkspaceController(
      project: const Project(projectId: 'p', name: 'Review'),
      store: _MemStore(),
      playerA: a,
      playerB: b,
    );
    await ws.loadClip(Stage.a, '/clips/a.mp4');

    final provisionalDef = PackDefinition.parse(
      placeholderPackJson.replaceFirst(
        '"event_id": "placeholder",',
        '"event_id": "placeholder", "provisional": true,',
      ),
    );
    final provisionalPack = PackInfo(provisionalDef, provisionalDef.events.first);

    final profBuilder = ProfileBuilder(
      engine: AnalysisEngine(pack: pack, pose: const StubPoseEstimator(styleSeed: 42)),
    );
    final refClips = await Future.wait([
      for (var i = 0; i < 15; i++)
        profBuilder.evaluate(
          ClipSource(clipId: 'r-$i', path: '/r$i', durationMs: 6000, fps: 30),
          displayName: 'r-$i',
        ),
    ]);
    final profile = (profBuilder.build(
      coachName: 'Coach',
      clips: refClips,
      newProfileId: 'prof-1',
      now: DateTime.utc(2026, 11, 4),
    ) as BuildReady).profile;

    final engine = AnalysisEngine(pack: pack);
    final s0Detail = await engine.analyzeDetailed(
      const ClipSource(clipId: 'c', path: '/c', durationMs: 6000, fps: 30, startFrame: 0, endFrame: 60),
    );
    final s1Detail = await engine.analyzeDetailed(
      const ClipSource(clipId: 'c', path: '/c', durationMs: 6000, fps: 30, startFrame: 70, endFrame: 130),
    );
    final strokes = [
      StrokeDetail(
        clipId: 'c',
        index: 0,
        startFrame: 0,
        endFrame: 60,
        fps: 30,
        detail: s0Detail,
        dropoutSeconds: 0,
        pack: pack,
      ),
      StrokeDetail(
        clipId: 'c',
        index: 1,
        startFrame: 70,
        endFrame: 130,
        fps: 30,
        detail: s1Detail,
        dropoutSeconds: 0,
        pack: pack,
      ),
    ];

    final analysis = AnalysisController(
      workspace: ws,
      pack: pack,
      listProfiles: () async => const [
        ProfileChoice(profileId: 'prof-1', version: 1, label: 'Coach · v1', path: '/p.zip'),
      ],
      loadBundle: (_) async => ProfileBundle(profile: profile, patchFiles: const {}),
      run: (clip, _, _) async => AnalysisDetail(
        s0Detail.outcome,
        s0Detail.phasePoseConfidence,
        strokes: 2,
        usableStrokes: 2,
        strokeDetails: strokes,
      ),
    );
    addTearDown(() async {
      analysis.dispose();
      ws.dispose();
      await a.dispose();
      await b.dispose();
    });

    final seeks = <Duration>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 420,
          height: 800,
          child: ListenableBuilder(
            listenable: analysis,
            builder: (_, _) => AnalysisPanel(
              analysis: analysis,
              pack: provisionalPack,
              contextual: true,
              onSeek: seeks.add,
            ),
          ),
        ),
      ),
    ));

    await tester.runAsync(analysis.analyze);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('provisional-badge')), findsOneWidget);
    expect(find.byKey(const Key('observation-style-chip')), findsOneWidget);
    expect(find.byKey(const Key('stroke-stepper')), findsOneWidget);
    expect(find.text('Stroke 1 of 2'), findsOneWidget);
    expect(find.byKey(const Key('phase-tabs')), findsOneWidget);
    expect(find.byKey(const Key('phase-tab-phase_1')), findsOneWidget);
    expect(find.byKey(const Key('phase-tab-phase_2')), findsOneWidget);
    expect(find.byKey(const Key('phase-tab-phase_3')), findsOneWidget);

    await tester.tap(find.byKey(const Key('phase-tab-phase_2')));
    await tester.pumpAndSettle();
    expect(find.text('Phase 2'), findsWidgets);

    await tester.tap(find.byKey(const Key('stroke-next')));
    await tester.pumpAndSettle();
    expect(find.text('Stroke 2 of 2'), findsOneWidget);
    expect(seeks.last, Duration(milliseconds: (70 * 1000 / 30).round()));

    // Tapping style-match chip switches into evidence/comparison view.
    await tester.tap(find.byKey(const Key('observation-style-chip')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('comparison')), findsOneWidget);

    await unmountApp(tester);
  });

  test('completed empty rerun clears stale landmarks while cancellation preserves them', () async {
    final a = _FpsPlayer(30);
    final b = _FpsPlayer(30);
    final ws = WorkspaceController(
      project: const Project(projectId: 'lm-clear', name: 'Landmarks'),
      store: _MemStore(),
      playerA: a,
      playerB: b,
    );
    await ws.loadClip(Stage.a, '/lm-clear.mp4');
    final clipId = ws.clipOn(Stage.a)!.clipId;

    var mode = 'with-landmarks';
    final gate = Completer<void>();
    final started = Completer<void>();
    final analysis = AnalysisController(
      workspace: ws,
      pack: pack,
      run: (_, _, _) async => throw UnimplementedError(),
      runCancellable: (clip, patches, reference, {cancel, onProgress, onLandmarks}) async {
        if (mode == 'with-landmarks') {
          onLandmarks?.call(0, List<double>.filled(66, 10.0), 100, 100);
          return AnalysisDetail(
            AnalysisFailure(
              AnalysisError(ErrorCode.lowPoseConfidence, 'first'),
            ),
            const {},
          );
        }
        if (mode == 'cancel') {
          onLandmarks?.call(0, List<double>.filled(66, 20.0), 100, 100);
          if (!started.isCompleted) started.complete();
          await gate.future;
          throw const AnalysisCancelledException();
        }
        // Completed run with zero emitted landmarks.
        return AnalysisDetail(
          AnalysisFailure(
            AnalysisError(ErrorCode.lowPoseConfidence, 'empty'),
          ),
          const {},
        );
      },
    );
    addTearDown(() async {
      analysis.dispose();
      ws.dispose();
      await a.dispose();
      await b.dispose();
    });

    // 1. First run emits landmarks.
    await analysis.analyze();
    expect(analysis.landmarksFor(clipId), hasLength(1));

    // 2. Cancelled rerun preserves previous landmarks.
    mode = 'cancel';
    final cancelRun = analysis.analyze();
    await started.future;
    analysis.cancel(clipId);
    gate.complete();
    await cancelRun;
    expect(analysis.landmarksFor(clipId), hasLength(1));
    expect(analysis.landmarksFor(clipId).single.xy.first, 10.0);

    // 3. Completed rerun with no landmarks clears the stale cache.
    mode = 'empty';
    await analysis.analyze();
    expect(analysis.landmarksFor(clipId), isEmpty);
  });
}
