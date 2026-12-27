import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:analysis_engine/analysis_engine.dart';
import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide ComparisonResult;
import 'package:path/path.dart' as p;
import 'package:strathvision/analysis/analysis_controller.dart';
import 'package:strathvision/data/database.dart';
import 'package:strathvision/data/stored_paths.dart';
import 'package:strathvision/media/picked_video.dart';
import 'package:strathvision/packs/pack_registry.dart';
import 'package:strathvision/profiles/profile_package.dart';
import 'package:strathvision/screens/athlete_picker.dart';
import 'package:strathvision/screens/workspace_route.dart';
import 'package:strathvision/screens/workspace_screen.dart';
import 'package:strathvision/vision/pose_service.dart';
import 'package:strathvision/workspace/project.dart';
import 'package:strathvision/workspace/workspace_controller.dart';

import 'support/fake_stage_player.dart';

class _MemStore implements ProjectStore {
  @override
  Future<void> saveProject(Project project) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final now = DateTime.utc(2026, 12, 1, 10);

  group('Probe 1: Analysis engine edge cases', () {
    test('handles empty, zero-duration, and single-frame tracks cleanly', () async {
      final packs = await loadPacks(rootBundle);
      final pack = activePack(packs, 'timber/underhand').analysisPack;

      for (final perStroke in [false, true]) {
        const zeroClip = ClipSource(clipId: 'z', path: '/z.mp4', durationMs: 0, fps: 30);
        final zeroRes = await AnalysisEngine(
          pack: pack,
          pose: const PrecomputedPoseEstimator(PoseTrack(fps: 30, frames: [])),
          implement: const GripImplementTracker(),
          phases: const EventPhaseDetector(),
          perStroke: perStroke,
        ).analyzeDetailed(zeroClip);
        expect(zeroRes.outcome, isA<AnalysisFailure>());
        expect(zeroRes.implementDropouts, isEmpty);

        const oneFrameClip = ClipSource(clipId: 'one', path: '/one.mp4', durationMs: 33, fps: 30);
        final onePose = PoseFrame(
          frame: 0,
          joints: {for (final j in Joint.values) j: const Vec3(0, 0, 0)},
          confidence: {for (final j in Joint.values) j: 0.9},
        );
        final oneRes = await AnalysisEngine(
          pack: pack,
          pose: PrecomputedPoseEstimator(PoseTrack(fps: 30, frames: [onePose])),
          implement: const GripImplementTracker(),
          phases: const EventPhaseDetector(),
          perStroke: perStroke,
        ).analyzeDetailed(oneFrameClip);
        expect(oneRes.outcome, isA<AnalysisFailure>());
        expect(oneRes.implementDropouts, isEmpty);
      }
    });

    test('downsampled 30fps (step 2) and 60fps (step 4) per-stroke tracks report no false dropouts', () async {
      final packs = await loadPacks(rootBundle);
      final pack = activePack(packs, 'timber/underhand').analysisPack;

      for (final (fps, step) in [(30.0, 2), (60.0, 4)]) {
        final clip = ClipSource(clipId: 'c-$fps', path: '/c.mp4', durationMs: 8000, fps: fps);
        final full = await const StubPoseEstimator(styleSeed: 42).estimate(clip);
        final downsampled = PoseTrack(
          fps: fps,
          frames: [
            for (var i = 0; i < full.frames.length; i += step) full.frames[i],
          ],
        );
        final detail = await AnalysisEngine(
          pack: pack,
          pose: PrecomputedPoseEstimator(downsampled),
          implement: const GripImplementTracker(),
          phases: const EventPhaseDetector(),
          perStroke: true,
        ).analyzeDetailed(clip);
        expect(detail.outcome, isA<AnalysisSuccess>());
        expect(detail.strokes, greaterThan(0));
        expect(detail.implementDropouts, isEmpty);
      }
    });
  });

  group('Probe 2: WorkspaceRoute dispose & AnalysisController races', () {
    testWidgets('disposing WorkspaceRoute during active analysis cancels cleanly without errors', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1600, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final packs = (await tester.runAsync(() => loadPacks(rootBundle)))!;
      final info = activePack(packs, 'timber/underhand');
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final started = Completer<void>();
      final neverFinishes = Completer<AnalysisDetail>();
      final project = Project(
        projectId: 'p-dispose',
        name: 'Dispose Probe',
        clips: [
          Clip(clipId: 'c1', path: '/fake/a.mp4', displayName: 'a.mp4', addedAt: now),
        ],
        workspace: const WorkspaceState(stageAClipId: 'c1'),
      );
      await tester.runAsync(() => db.saveProject(project));

      await tester.pumpWidget(
        MaterialApp(
          home: WorkspaceRoute(
            db: db,
            project: project,
            pack: info,
            availablePacks: packs,
            initialClipPath: '/fake/a.mp4',
            initialEventConfirmed: true,
            playerFactory: FakeStagePlayer.new,
            sourceSignature: (_) async => 'sig-a',
            analysisRunner: (clip, patches, ref) {
              if (!started.isCompleted) started.complete();
              return neverFinishes.future;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('analyze')));
      await tester.pump();
      expect(started.isCompleted, isTrue);
      expect(find.byKey(const Key('analysis-running')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(Duration.zero);

      neverFinishes.complete(
        AnalysisDetail(
          AnalysisFailure(AnalysisError(ErrorCode.analysisUnavailable, 'late')),
          const {},
        ),
      );
      await tester.pump();
    });

    test('BUG: AnalysisController.selectProfile while running drops profile switch and leaves analysis null', () async {
      final packs = await loadPacks(rootBundle);
      final info = activePack(packs, 'timber/underhand');
      final ws = WorkspaceController(
        project: Project(
          projectId: 'p-race',
          name: 'Race',
          clips: [Clip(clipId: 'c1', path: '/a.mp4', displayName: 'a.mp4', addedAt: now)],
          workspace: const WorkspaceState(stageAClipId: 'c1'),
        ),
        store: _MemStore(),
        playerA: FakeStagePlayer(),
        playerB: FakeStagePlayer(),
      );
      await ws.restore();
      addTearDown(ws.dispose);

      final gate1 = Completer<void>();
      var runCount = 0;
      final ctrl = AnalysisController(
        workspace: ws,
        pack: info.analysisPack,
        listProfiles: () async => const [
          ProfileChoice(profileId: 'prof', version: 1, label: 'P1', path: '/p1.json'),
          ProfileChoice(profileId: 'prof', version: 2, label: 'P2', path: '/p2.json'),
        ],
        loadBundle: (path) async => ProfileBundle(
          profile: Profile(
            profileId: 'prof',
            version: path.contains('p1') ? 1 : 2,
            coachName: 'Coach',
            packId: info.packId,
            eventId: info.eventId,
            metricSchemaVersion: info.analysisPack.metricSchemaVersion,
            createdAt: now,
            sourceClipCount: 15,
            minClipsMet: true,
            selfConsistencyPassed: true,
            notes: '',
            metrics: const {
              'entry_slope': ProfileMetric(
                center: -65,
                spread: 8,
                weight: 2,
                unit: '°',
                phase: 'downswing',
              ),
            },
          ),
          patchFiles: const {},
        ),
        run: (_, _, _) async => throw UnimplementedError(),
        runCancellable: (clip, patches, ref, {onProgress, cancel, onLandmarks}) async {
          runCount++;
          if (runCount == 1) {
            await gate1.future;
          }
          if (cancel?.isCancelled == true) throw const AnalysisCancelledException();
          return AnalysisEngine(
            pack: info.analysisPack,
            pose: const StubPoseEstimator(styleSeed: 42),
          ).analyzeDetailed(clip, reference: ref);
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.refreshProfiles();
      expect(ctrl.selectedProfile?.version, 1);

      final f1 = ctrl.analyze();
      await Future<void>.delayed(Duration.zero);
      expect(ctrl.running, isTrue);

      final f2 = ctrl.selectProfile(ctrl.choices[1]);
      gate1.complete();
      await Future.wait([f1, f2]);

      expect(ctrl.selectedProfile?.version, 2);
      expect(ctrl.analysis, isNotNull, reason: 'Result should match selected profile v2, not stale v1');
      expect(ctrl.analysis!.profileKey, 'prof@2');
    });
  });

  group('Probe 3: Drift & orphan cleanup edge cases', () {
    test('BUG: pruneOrphanedImportedClips deletes active clips when supportDir traverses a symlink', () async {
      final root = await Directory.systemTemp.createTemp('sv-symlink-probe-');
      addTearDown(() => root.delete(recursive: true));

      final realSupport = await Directory(p.join(root.path, 'real_support')).create();
      final linkSupport = await Link(p.join(root.path, 'link_support')).create(realSupport.path);

      final activeViaLink = await retainPickedVideo(
        (await File(p.join(root.path, 'src.mp4')).writeAsBytes([1, 2, 3])).path,
        onIOS: true,
        supportDirectory: () async => Directory(linkSupport.path),
      );
      final orphan = await retainPickedVideo(
        (await File(p.join(root.path, 'src2.mp4')).writeAsBytes([4, 5, 6])).path,
        onIOS: true,
        supportDirectory: () async => Directory(linkSupport.path),
      );

      final canonicalActive = File(activeViaLink).resolveSymbolicLinksSync();
      final deleted = await pruneOrphanedImportedClips(
        [canonicalActive],
        supportDirectory: () async => Directory(linkSupport.path),
      );

      expect(File(orphan).existsSync(), isFalse);
      expect(
        File(activeViaLink).existsSync(),
        isTrue,
        reason: 'Active clip referenced via symlink-resolved path must not be pruned',
      );
      expect(deleted, 1);
    });

    test('renameProfile on nested coach/profile.json preserves patches and loads via readProfileBundle', () async {
      final support = await Directory.systemTemp.createTemp('sv-nested-zip-');
      addTearDown(() => support.delete(recursive: true));
      final db = AppDatabase(
        NativeDatabase.memory(),
        StoredPaths(onIOS: true, supportDirectory: () async => support),
        () async => support,
      );
      addTearDown(db.close);

      final profilesDir = await Directory(p.join(support.path, 'profiles')).create(recursive: true);
      final zipPath = p.join(profilesDir.path, 'coach.zip');
      final profile = Profile(
        profileId: 'prof-nested',
        version: 1,
        coachName: 'Old Coach',
        packId: 'timber',
        eventId: 'underhand',
        metricSchemaVersion: 'timber-underhand-1',
        createdAt: now,
        sourceClipCount: 15,
        minClipsMet: true,
        selfConsistencyPassed: true,
        notes: '',
        metrics: const {
          'entry_slope': ProfileMetric(center: -65, spread: 8, weight: 2, unit: '°', phase: 'downswing'),
        },
      );
      final archive = Archive()
        ..add(ArchiveFile.bytes('coach/profile.json', utf8.encode(jsonEncode(profile.toJson()))))
        ..add(ArchiveFile.bytes('coach/specialist_patches/slope.patch', utf8.encode('patch-data')));
      await File(zipPath).writeAsBytes(ZipEncoder().encode(archive));
      await db.saveProfile(await readProfilePackage(zipPath), zipPath);

      await db.renameProfile('prof-nested', 1, 'Updated Coach');
      final bundle = await readProfileBundle(zipPath);
      expect(bundle.profile.coachName, 'Updated Coach');
      expect(bundle.patchFiles['slope.patch'], 'patch-data');
    });
  });

  Future<void> settleAthlete(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
  }

  group('Probe 5: Widget interaction probes', () {
    testWidgets('AthletePicker empty-box manual point fallback works at desktop size', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const clip = ClipSource(clipId: 'c1', path: '/c1.mp4', durationMs: 2000, fps: 30);
      const found = AthleteTrack(
        track: PoseTrack(fps: 30, frames: []),
        target: null,
        ambiguous: false,
        orientationSure: true,
        candidatesFrame: 0,
        candidates: [],
      );
      AthleteChoice? chosen;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => FilledButton(
              key: const Key('open'),
              onPressed: () async {
                chosen = await showAthletePicker(
                  context,
                  clip: clip,
                  found: found,
                  load: (_, _, _) async => PeopleFrame(
                    rgba: Uint8List(4 * 4 * 4)..fillRange(0, 4 * 4 * 4, 255),
                    width: 4,
                    height: 4,
                    people: const [],
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );

      await tester.tap(find.byKey(const Key('open')));
      await tester.pump();
      await settleAthlete(tester);

      expect(find.text('Nobody found in this view.'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const Key('athlete-confirm'))).onPressed, isNull);

      final imgRect = tester.getRect(find.byKey(const Key('athlete-picker-image')));
      await tester.tapAt(imgRect.center);
      await tester.pump();

      expect(find.text('Manual point selected.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('athlete-confirm')));
      await settleAthlete(tester);

      expect(chosen, isA<FollowPerson>());
      final target = (chosen! as FollowPerson).target;
      expect(target.x, closeTo(0.5, 0.05));
      expect(target.y, closeTo(0.5, 0.05));
    });

    testWidgets('BUG: AthletePicker hangs on load error instead of showing failure state', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const clip = ClipSource(clipId: 'c1', path: '/c1.mp4', durationMs: 2000, fps: 30);
      const found = AthleteTrack(
        track: PoseTrack(fps: 30, frames: []),
        target: null,
        ambiguous: false,
        orientationSure: true,
        candidatesFrame: 0,
        candidates: [],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AthletePicker(
              clip: clip,
              found: found,
              load: (_, _, _) => Future<PeopleFrame?>.error(StateError('decode error')),
            ),
          ),
        ),
      );
      await settleAthlete(tester);

      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('This frame could not be shown.'), findsOneWidget);
    });

    testWidgets('BUG: AthletePicker overflows vertically in 800x600 window', (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const clip = ClipSource(clipId: 'c1', path: '/c1.mp4', durationMs: 2000, fps: 30);
      const found = AthleteTrack(
        track: PoseTrack(fps: 30, frames: []),
        target: null,
        ambiguous: false,
        orientationSure: true,
        candidatesFrame: 0,
        candidates: [],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AthletePicker(
              clip: clip,
              found: found,
              load: (_, _, _) async => PeopleFrame(
                rgba: Uint8List(4 * 4 * 4)..fillRange(0, 4 * 4 * 4, 255),
                width: 4,
                height: 4,
                people: const [],
              ),
            ),
          ),
        ),
      );
      await settleAthlete(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('WorkspaceScreen Grade a moment handles event-picker dismiss then confirm', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final playerA = FakeStagePlayer();
      final playerB = FakeStagePlayer();
      final ws = WorkspaceController(
        project: Project(
          projectId: 'p-grade',
          name: 'Grade Probe',
          clips: [Clip(clipId: 'c1', path: '/a.mp4', displayName: 'a.mp4', addedAt: now)],
          workspace: const WorkspaceState(stageAClipId: 'c1'),
        ),
        store: _MemStore(),
        playerA: playerA,
        playerB: playerB,
      );
      await tester.runAsync(ws.restore);
      addTearDown(ws.dispose);

      var confirmed = false;
      var shouldConfirm = false;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) => WorkspaceScreen(
              controller: ws,
              eventConfirmed: confirmed,
              onChooseEvent: () async {
                if (shouldConfirm) {
                  setState(() => confirmed = true);
                }
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // First attempt: dismiss event chooser -> must NOT enter marking mode.
      await tester.tap(find.byKey(const Key('quick-grade')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mark-green')), findsNothing);

      // Second attempt: confirm event -> enters marking mode in one step.
      shouldConfirm = true;
      await tester.tap(find.byKey(const Key('quick-grade')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mark-green')), findsOneWidget);
    });
  });
}
