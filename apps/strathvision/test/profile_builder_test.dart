import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:analysis_engine/analysis_engine.dart';
import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:strathvision/data/database.dart';
import 'package:strathvision/design/sv_theme.dart';
import 'package:strathvision/packs/placeholder_pack.dart';
import 'package:strathvision/profiles/builder_controller.dart';
import 'package:strathvision/profiles/clip_probe.dart';
import 'package:strathvision/profiles/profile_export.dart';
import 'package:strathvision/profiles/profile_package.dart';
import 'package:strathvision/screens/library_screen.dart';
import 'package:strathvision/screens/profile_builder_screen.dart';
import 'package:strathvision/vision/athlete.dart';
import 'package:strathvision/vision/person_detector.dart';
import 'package:strathvision/vision/pose_service.dart';

/// Phase 4 through the UI: import reference clips, see each judged, build,
/// get a ready profile in the Library (or a structured rejection), and the
/// stored package matches the contract.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase db;
  late Directory store;
  late List<String> pickQueue;
  late List<(String, List<int>)> saved;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    store = Directory.systemTemp.createTempSync('sv_profiles');
    pickQueue = [];
    saved = [];
  });
  tearDown(() async {
    await db.close();
    store.deleteSync(recursive: true);
  });

  final pack = placeholderPack.analysisPack;
  // One synthetic "coach": every clip shares a style.
  final engine = AnalysisEngine(
    pack: pack,
    pose: const StubPoseEstimator(styleSeed: 42),
  );

  late ProfileBuilderController ctl;
  ProfileBuilderController controller(AppDatabase db, PackInfo active) =>
      ctl = ProfileBuilderController(
        pack: pack,
        fingerprint: (path) async => path, // synthetic fixture identity
        probe: (path) async => path.contains('broken')
            ? null
            : const ClipInfo(durationMs: 6000, fps: 30),
        evaluate: (clip, name) =>
            ProfileBuilder(engine: engine).evaluate(clip, displayName: name),
        store: (profile) => storeProfilePackage(profile, store),
        save: (name, bytes) async {
          saved.add((name, bytes));
          return '/saved/$name';
        },
        install: (meta, path) => db.saveProfile(meta, path),
        clock: () => DateTime.utc(2026, 11, 4, 12),
      );

  /// Build writes and re-reads the package on disk: real I/O.
  Future<void> build(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('build')));
    await tester.pump();
    for (var i = 0; i < 500 && ctl.building; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(ctl.building, isFalse, reason: 'build did not finish');
    await tester.pumpAndSettle();
  }

  Future<void> pumpLibrary(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: LibraryScreen(
          db: db,
          profileBuilder: controller,
          pickClips: () async {
            final out = [...pickQueue];
            pickQueue.clear();
            return out;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(Key(key)).first);
    await tester.pumpAndSettle();
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  }

  testWidgets('15 clean clips → ready profile in the Library + valid package', (
    tester,
  ) async {
    await pumpLibrary(tester);
    await tap(tester, 'build-profile');
    expect(find.text('Add 15 or more clips of one person'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.byKey(const Key('build'))).onPressed,
      isNull,
    );

    await tester.enterText(
      find.byKey(const Key('coach-name')),
      'Synthetic Coach',
    );
    pickQueue.addAll([
      for (var i = 0; i < 15; i++) '/ref/swing_$i.mp4',
      '/ref/broken.mp4',
    ]);
    await tap(tester, 'add-clips');
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();

    expect(find.text('15 clean clips · enough to build'), findsOneWidget);
    expect(
      find.text('This file could not be opened as video.'),
      findsOneWidget,
    );

    await build(tester);
    expect(find.byKey(const Key('build-ready')), findsOneWidget);
    expect(find.text('Synthetic Coach · v1 is ready'), findsOneWidget);

    // Stored package: zip with profile.json + empty specialist_patches/,
    // and the manifest validates against INTERFACES.md.
    final files = store.listSync().whereType<File>().toList();
    expect(files, hasLength(1));
    final zip = ZipDecoder().decodeBytes(files.single.readAsBytesSync());
    final names = zip.files.map((f) => f.name).toList();
    expect(
      names,
      containsAll(['profile.json', 'specialist_patches/']),
    );
    final manifest = jsonDecode(
      utf8.decode(
        zip.files.firstWhere((f) => f.name == 'profile.json').content
            as List<int>,
      ),
    );
    expect(validateProfile(manifest), isEmpty);
    expect(manifest['source_clip_count'], 15);
    expect(manifest['quality_gates']['self_consistency_passed'], isTrue);
    expect(manifest['metrics'], hasLength(pack.metrics.length));
    // The importer accepts it too.
    final meta = await tester.runAsync(
      () => readProfilePackage(files.single.path),
    );
    expect(meta!.coachName, 'Synthetic Coach');

    await tap(tester, 'save-package');
    expect(saved.single.$1, 'Synthetic_Coach_v1.zip');
    expect(find.byKey(const Key('saved')), findsOneWidget);

    // Back in the Library the profile is listed and ready.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Synthetic Coach · v1'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('too few clean clips → structured rejection, nothing stored', (
    tester,
  ) async {
    await pumpLibrary(tester);
    await tap(tester, 'build-profile');
    await tester.enterText(find.byKey(const Key('coach-name')), 'Coach');
    pickQueue.addAll([for (var i = 0; i < 9; i++) '/ref/s_$i.mp4']);
    await tap(tester, 'add-clips');
    expect(find.text('9 of 15 clean clips'), findsOneWidget);

    await build(tester);
    expect(find.byKey(const Key('build-rejected')), findsOneWidget);
    expect(find.text('INSUFFICIENT_CLIPS'), findsOneWidget);
    expect(
      find.text('Add 6 more clean clips to build this profile.'),
      findsOneWidget,
    );
    expect(store.listSync(), isEmpty);

    // Adding clips clears the old verdict.
    pickQueue.addAll([for (var i = 9; i < 15; i++) '/ref/s_$i.mp4']);
    await tap(tester, 'add-clips');
    expect(find.byKey(const Key('build-rejected')), findsNothing);
    await build(tester);
    expect(find.byKey(const Key('build-ready')), findsOneWidget);
    await unmount(tester);
  });

  test('package file name is filesystem-safe', () {
    final p = Profile(
      profileId: 'id',
      version: 3,
      coachName: ' Jo / "Ace" ',
      packId: 'p',
      eventId: 'e',
      metricSchemaVersion: 'v',
      createdAt: DateTime.utc(2026),
      sourceClipCount: 15,
      minClipsMet: true,
      selfConsistencyPassed: true,
      notes: '',
      metrics: const {},
    );
    expect(packageFileName(p), 'Jo_Ace_v3.zip');
  });

  test('isolate evaluator judges a clip off the UI isolate', () async {
    final q = await isolateEvaluator(pack)(
      const ClipSource(clipId: 'c', path: '/x.mp4', durationMs: 6000, fps: 30),
      'x',
    );
    expect(q.usable, isTrue);
  });

  testWidgets('inline athlete picker resolves ambiguous clip without losing staged clips', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final targets = <String, AthleteTarget>{};
    final syntheticTrack = await const StubPoseEstimator(styleSeed: 42).estimate(
      const ClipSource(clipId: 'c', path: '/ref/ambig.mp4', durationMs: 6000, fps: 30),
    );

    final controller = ProfileBuilderController(
      pack: pack,
      fingerprint: (path) async => path,
      probe: (_) async => const ClipInfo(durationMs: 6000, fps: 30),
      athleteTargets: targets,
      evaluate: visionEvaluator(
        pack,
        load: (clip) async {
          if (clip.path.contains('ambig') && targets[clip.path] == null) {
            return AthleteTrack(
              track: syntheticTrack,
              target: null,
              ambiguous: true,
              orientationSure: true,
              candidatesFrame: 15,
              candidates: const [
                PersonBox(0.1, 0.1, 0.4, 0.9, 0.9),
                PersonBox(0.6, 0.1, 0.9, 0.9, 0.85),
              ],
            );
          }
          return AthleteTrack(
            track: syntheticTrack,
            target: targets[clip.path] ??
                const AthleteTarget(quarterTurns: 0, frame: 0, x: 0.5, y: 0.5),
            ambiguous: false,
            orientationSure: true,
            candidatesFrame: 0,
            candidates: const [],
          );
        },
      ),
      store: (profile) => storeProfilePackage(profile, store),
      save: (name, bytes) async => '/saved/$name',
      install: (meta, path) => db.saveProfile(meta, path),
      clock: () => DateTime.utc(2026, 11, 4, 12),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: SvTheme.light(),
        home: ProfileBuilderScreen(
          controller: controller,
          pickClips: () async => ['/ref/clean.mp4', '/ref/ambig.mp4'],
          loadPeople: (_, frame, turns) async => PeopleFrame(
            rgba: Uint8List(20 * 20 * 4)..fillRange(0, 20 * 20 * 4, 255),
            width: 20,
            height: 20,
            people: const [
              PersonBox(0.1, 0.1, 0.4, 0.9, 0.9),
              PersonBox(0.6, 0.1, 0.9, 0.9, 0.85),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('add-clips')).first);
    await tester.pump();

    // Wait for Isolate.run evaluation of both clips to complete.
    for (var i = 0; i < 200 && controller.checking; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(controller.checking, isFalse);
    await tester.pumpAndSettle();

    expect(controller.clips, hasLength(2));
    expect(controller.usableCount, 1);
    expect(find.byKey(const Key('pick-athlete-ambig')), findsOneWidget);
    expect(find.text('Pick athlete'), findsOneWidget);

    await tester.tap(find.byKey(const Key('pick-athlete-ambig')));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('athlete-picker')), findsOneWidget);

    // Tap the first person box inside the picker image.
    final rect = tester.getRect(find.byKey(const Key('athlete-picker-image')));
    await tester.tapAt(Offset(rect.left + rect.width * 0.25, rect.top + rect.height * 0.5));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('athlete-confirm')));
    await tester.pump();

    for (var i = 0; i < 200 && controller.checking; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(controller.checking, isFalse);
    await tester.pumpAndSettle();

    // Both staged clips remain and both are now clean.
    expect(controller.clips, hasLength(2));
    expect(controller.usableCount, 2);
    expect(find.text('Change athlete'), findsOneWidget);

    // Re-opening and choosing automatic clears the inline override.
    await tester.tap(find.byKey(const Key('pick-athlete-ambig')));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('athlete-automatic')));
    await tester.pump();
    for (var i = 0; i < 200 && controller.checking; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(controller.checking, isFalse);
    await tester.pumpAndSettle();
    expect(controller.usableCount, 1);
    expect(find.text('Pick athlete'), findsOneWidget);

    await unmount(tester);
  });

  for (final dark in [false, true]) {
    testWidgets(
      'BuildReady save-package and texts meet >=4.5:1 contrast (${dark ? "dark" : "light"})',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 1600);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        double contrast(Color a, Color b) {
          final la = a.computeLuminance(), lb = b.computeLuminance();
          return ((la > lb ? la : lb) + 0.05) / ((la < lb ? la : lb) + 0.05);
        }

        final theme = dark ? SvTheme.dark() : SvTheme.light();
        final c = ProfileBuilderController(
          pack: pack,
          fingerprint: (path) async => path,
          probe: (_) async => const ClipInfo(durationMs: 6000, fps: 30),
          evaluate: (clip, name) =>
              ProfileBuilder(engine: engine).evaluate(clip, displayName: name),
          store: (profile) => storeProfilePackage(profile, store),
          save: (name, bytes) async => '/saved/$name',
          install: (meta, path) => db.saveProfile(meta, path),
          clock: () => DateTime.utc(2026, 11, 4, 12),
        );
        addTearDown(c.dispose);
        c.setCoachName('Contrast Coach');
        await tester.runAsync(() async {
          await c.addClips([for (var i = 0; i < 15; i++) '/ref/c_$i.mp4']);
          await c.build();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: ProfileBuilderScreen(controller: c),
          ),
        );
        await tester.pumpAndSettle();

        final card = tester.widget<Card>(find.byKey(const Key('build-ready')));
        final bg = card.color!;

        final button = tester.widget<OutlinedButton>(
          find.byKey(const Key('save-package')),
        );
        final fg = button.style!.foregroundColor!.resolve(const {});
        final iconColor = button.style!.iconColor!.resolve(const {});
        expect(fg, isNotNull);
        expect(iconColor, isNotNull);
        expect(contrast(fg!, bg), greaterThanOrEqualTo(4.5));
        expect(contrast(iconColor!, bg), greaterThanOrEqualTo(4.5));

        final texts = tester.widgetList<Text>(
          find.descendant(
            of: find.byKey(const Key('build-ready')),
            matching: find.byType(Text),
          ),
        );
        for (final t in texts) {
          final color = t.style?.color ?? fg;
          expect(contrast(color, bg), greaterThanOrEqualTo(4.5));
        }

        await unmount(tester);
      },
    );
  }
}
