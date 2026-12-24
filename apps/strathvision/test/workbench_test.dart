import 'dart:io';

import 'package:analysis_engine/analysis_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide ComparisonResult;
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:strathvision/analysis/analysis_controller.dart';
import 'package:strathvision/data/database.dart';
import 'package:strathvision/screens/library_screen.dart';
import 'package:strathvision/packs/pack_registry.dart';
import 'package:strathvision/profiles/clip_probe.dart';
import 'package:strathvision/profiles/profile_export.dart';
import 'package:strathvision/profiles/profile_package.dart';
import 'package:strathvision/screens/workbench_screen.dart';
import 'package:strathvision/workbench/workbench_controller.dart';
import 'package:strathvision/workspace/project.dart';
import 'package:strathvision/workspace/workspace_controller.dart';

import 'support/fake_stage_player.dart';

class _Store implements ProjectStore {
  @override
  Future<void> saveProject(Project p) async {}
}

/// Phase 7 acceptance in the app: residual-head harness and deterministic
/// pack-driven usability/priority rules on the phone path.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AnalysisPack pack;
  late Profile coach;

  setUpAll(() async {
    final packs = await loadPacks(rootBundle);
    pack = activePack(packs, 'timber/underhand').analysisPack;
    final b = ProfileBuilder(
        engine: AnalysisEngine(pack: pack, pose: const StubPoseEstimator(styleSeed: 42)));
    final q = await Future.wait([
      for (var i = 0; i < 15; i++)
        b.evaluate(ClipSource(clipId: 'ref-$i', path: '/r', durationMs: 6000, fps: 30),
            displayName: 'r$i'),
    ]);
    final fitted =
        (b.build(coachName: 'Coach', clips: q, newProfileId: 'prof-1', now: DateTime.utc(2026))
                as BuildReady)
            .profile;
    // A reference 3° off on entry slope: the coach's own clips show a
    // systematic slope bias the head should learn to remove.
    final m = fitted.metrics['entry_slope']!;
    coach = Profile.fromJson({
      ...fitted.toJson(),
      'metrics': {
        ...fitted.toJson()['metrics'] as Map,
        'entry_slope': ProfileMetric(
                center: m.center + 3, spread: m.spread, weight: m.weight,
                unit: m.unit, phase: m.phase)
            .toJson(),
      },
    });
  });

  ({Profile profile, Map<String, String> patches})? written;
  WorkbenchController controller({VersionWriter? write}) => WorkbenchController(
        pack: pack,
        bundle: ProfileBundle(profile: coach, patchFiles: const {}),
        probe: (path) async => const ClipInfo(durationMs: 6000, fps: 30),
        // Coach clips: same style as the reference clips.
        analyze: (clip, reference, patches) => AnalysisEngine(
                pack: pack,
                pose: const StubPoseEstimator(styleSeed: 42),
                heads: applyPatches(headsFor(pack), patches))
            .analyzeDetailed(clip, reference: reference),
        write: write ?? (profile, patches) async {
          written = (profile: profile, patches: patches);
          return '/store/${profile.profileId}_v${profile.version}.zip';
        },
        clock: () => DateTime.utc(2026, 11, 4),
        // Deterministic ids: the stub pose is seeded by clip id.
        clipId: (path) => 'ref-${path.replaceAll(RegExp(r'[^0-9]'), '')}',
      );

  Future<void> pump(WidgetTester tester, WorkbenchController c, List<String> clips) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: WorkbenchScreen(controller: c, title: 'Coach · v1', pickClips: () async => clips),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(Key(key)));
    await tester.pumpAndSettle();
  }

  testWidgets('failing slope bias is patched on the workbench, saved as v2',
      (tester) async {
    written = null;
    final c = controller();
    await pump(tester, c, [for (var i = 0; i < 15; i++) '/coach/swing_$i.mp4']);

    await tap(tester, 'add-probe-clips');
    expect(find.text('15 clips'), findsOneWidget);
    expect(find.byKey(const Key('probe-table')), findsOneWidget);
    final before = c.baseline!;
    expect(before['slope_bias']!.abs(), greaterThan(1.5)); // failing

    await tap(tester, 'run-harness');
    expect(find.byKey(const Key('patch-accepted')), findsOneWidget,
        reason: c.run!.decision.reasons.join('\n'));
    final run = c.run!;
    expect(run.after['slope_bias']!.abs(), lessThanOrEqualTo(before['slope_bias']!.abs() - 0.8));
    expect(run.after['slope_error_deg']!, lessThanOrEqualTo(before['slope_error_deg']!));
    expect(run.after['phase_stability']!,
        closeTo(before['phase_stability']!, 0.05 * before['phase_stability']!));

    await tap(tester, 'save-version');
    expect(find.byKey(const Key('workbench-saved')), findsOneWidget);
    final w = written!;
    expect(w.profile.version, 2);
    expect(w.profile.profileId, 'prof-1');
    expect(w.patches.keys, ['slope_residual_v1.patch']);
    expect(validateProfile(w.profile.toJson()), isEmpty);
    c.dispose();
  });

  testWidgets('save button stays disabled with no pending patch', (tester) async {
    final c = controller();
    await pump(tester, c, const []);
    expect(tester.widget<FilledButton>(find.byKey(const Key('save-version'))).onPressed, isNull);
    c.dispose();
  });

  testWidgets('occupied-version failure is visible and retains pending work', (tester) async {
    final c = controller(write: (_, _) async {
      throw StateError('Version 2 already exists. Open the latest version.');
    });
    await pump(tester, c, [for (var i = 0; i < 15; i++) '/coach/swing_$i.mp4']);
    await tap(tester, 'add-probe-clips');
    await tap(tester, 'run-harness');
    await tap(tester, 'save-version');
    expect(find.byKey(const Key('workbench-save-error')), findsOneWidget);
    expect(find.textContaining('Open the latest version'), findsOneWidget);
    expect(c.savedPath, isNull);
    expect(c.hasChanges, isTrue);
    expect(c.saving, isFalse);
    expect(tester.takeException(), isNull);
    c.dispose();
  });

  test('package with patch imports cleanly and runs deterministic rules on the phone path', () async {
    final c = controller();
    await c.addProbeClips([for (var i = 0; i < 15; i++) '/coach/s$i.mp4']);
    c.runHarness();
    expect(c.run!.decision.accepted, isTrue);
    await c.save();
    final w = written!;

    // Write and re-read through the importer, as a phone would.
    final dir = Directory.systemTemp.createTempSync('sv_wb');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = await storeProfilePackage(w.profile, dir, patches: w.patches);
    final meta = await readProfilePackage(path);
    expect(meta.version, 2);
    final bundle = await readProfileBundle(path);
    expect(bundle.patchFiles.keys, ['slope_residual_v1.patch']);

    // Phone-side analysis: deterministic pack rules, no external compiler.
    final ws = WorkspaceController(
      project: const Project(projectId: 'p', name: 'R'),
      store: _Store(),
      playerA: FakeStagePlayer(clipDuration: const Duration(seconds: 6)),
      playerB: FakeStagePlayer(),
      attributes: const ['Slope'],
    );
    final saved = <ComparisonResult>[];
    final analysis = AnalysisController(
      workspace: ws,
      pack: pack,
      run: (clip, patches, reference) => AnalysisEngine(
              pack: pack,
              pose: const StubPoseEstimator(styleSeed: 2),
              heads: applyPatches(headsFor(pack), patches))
          .analyzeDetailed(clip, reference: reference),
      listProfiles: () async => [
        ProfileChoice(profileId: 'prof-1', version: 2, label: 'Coach · v2', path: path),
      ],
      loadBundle: (_) async => bundle,
      saveResult: (r) async => saved.add(r),
    );
    await ws.loadClip(Stage.a, '/clips/athlete.mp4');
    await analysis.analyze();
    final r = saved.single;
    expect(r.appliedPatches, ['slope_residual_v1']);
    expect(analysis.analysis!.focus, isNull,
        reason: 'priority suggestion cannot override uncertain phase measurements');
    // Stub tracker confidence is 0.8 and stub phases 0.5: usable.
    expect(analysis.analysis!.usable, isTrue);
    expect(r.warnings.where((x) => x.contains('usable threshold')), isEmpty);
    analysis.dispose();
    ws.dispose();
    c.dispose();
  });

  testWidgets('Library profile tile opens the workbench', (tester) async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final packs = await tester.runAsync(() => loadPacks(rootBundle));
    final db = AppDatabase(NativeDatabase.memory());
    final dir = Directory.systemTemp.createTempSync('sv_lib');
    final path = await tester.runAsync(() async {
      final path = await storeProfilePackage(coach, dir);
      await db.saveProfile(await readProfilePackage(path), path);
      return path;
    });
    expect(path, isNotNull);
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    String? opened;
    await tester.pumpWidget(MaterialApp(
      home: LibraryScreen(
        db: db,
        packs: packs!,
        workbench: (row, active) async {
          opened = '${row.profileId}@${row.version} ${active.key}';
          return controller();
        },
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('workbench-prof-1-1')));
    await tester.pumpAndSettle();
    expect(opened, 'prof-1@1 timber/underhand');
    expect(find.text('Workbench · Coach · v1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
    await tester.runAsync(db.close);
    dir.deleteSync(recursive: true);
  });
}
