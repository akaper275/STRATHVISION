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
import 'package:strathvision/data/database.dart';
import 'package:strathvision/data/stored_paths.dart';
import 'package:strathvision/media/picked_video.dart';
import 'package:strathvision/packs/pack_registry.dart';
import 'package:strathvision/profiles/profile_export.dart';
import 'package:strathvision/profiles/profile_package.dart';
import 'package:strathvision/screens/footage_library_screen.dart';
import 'package:strathvision/screens/library_screen.dart';
import 'package:strathvision/workspace/project.dart';
import 'package:strathvision/workspace/review_presentation.dart';

import 'support/fake_stage_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  final now = DateTime.utc(2026, 11, 4, 9);

  Profile makeProfile({
    String id = 'prof-1',
    int version = 1,
    String coach = 'Coach A',
  }) => Profile(
    profileId: id,
    version: version,
    coachName: coach,
    packId: 'timber',
    eventId: 'underhand',
    metricSchemaVersion: 'timber-underhand-1',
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
  );

  ComparisonResult makeComparison(
    String resultId,
    String clipId, {
    String profileId = 'prof-1',
    int version = 1,
  }) => ComparisonResult(
    resultId: resultId,
    clipId: clipId,
    profileId: profileId,
    profileVersion: version,
    overallScore: 0.82,
    rankedDeltas: const [],
    metricsUsed: 1,
    metricsMissing: const [],
    lowConfidencePhases: const [],
    nearestReferenceClipIds: const [],
    warnings: const [],
    appliedPatches: const [],
  );

  group('AppDatabase lifecycle', () {
    late Directory support;
    late Directory externalDir;
    late AppDatabase db;

    setUp(() async {
      support = await Directory.systemTemp.createTemp('sv-lifecycle-support-');
      externalDir = await Directory.systemTemp.createTemp('sv-lifecycle-ext-');
      db = AppDatabase(
        NativeDatabase.memory(),
        StoredPaths(onIOS: false, supportDirectory: () async => support),
        () async => support,
      );
    });

    tearDown(() async {
      await db.close();
      if (await support.exists()) await support.delete(recursive: true);
      if (await externalDir.exists()) await externalDir.delete(recursive: true);
    });

    test('renameProject updates name and preserves project content', () async {
      final project = Project(
        projectId: 'p1',
        name: 'Original Name',
        clips: [
          Clip(
            clipId: 'c1',
            path: '/clips/a.mp4',
            displayName: 'a.mp4',
            addedAt: now,
          ),
        ],
        annotations: [
          Annotation(
            annotationId: 'n1',
            clipId: 'c1',
            timeMs: 500,
            text: 'Keep note',
            createdAt: now,
          ),
        ],
        marks: [
          Mark(
            markId: 'm1',
            clipId: 'c1',
            timeMs: 500,
            attribute: 'Slope',
            label: MarkLabel.green,
            author: MarkAuthor.coach,
            createdAt: now,
          ),
        ],
        syncRelationships: [
          SyncRelationship(
            clipAId: 'c1',
            clipBId: 'c2',
            offsetMs: 120,
            createdAt: now,
          ),
        ],
      );
      await db.saveProject(project);
      await db.renameProject('p1', '   ');
      expect((await db.loadProject('p1'))!.name, 'Original Name');

      await db.renameProject('p1', '  Renamed Session  ');
      final loaded = (await db.loadProject('p1'))!;
      expect(loaded.name, 'Renamed Session');
      expect(loaded.clips.single.path, '/clips/a.mp4');
      expect(loaded.annotations.single.text, 'Keep note');
      expect(loaded.marks.single.markId, 'm1');
      expect(loaded.syncRelationships.single.offsetMs, 120);
      final rows = await db.select(db.projectRows).get();
      expect(rows.single.name, 'Renamed Session');
    });

    test(
      'deleteProject removes project, comparisons, and presentation settings',
      () async {
        await db.saveProject(const Project(projectId: 'p1', name: 'One'));
        await db.saveProject(const Project(projectId: 'p2', name: 'Two'));
        await db.saveComparison(
          projectId: 'p1',
          result: makeComparison('r1', 'c1'),
          at: now,
        );
        await db.saveComparison(
          projectId: 'p2',
          result: makeComparison('r2', 'c2'),
          at: now,
        );
        final store = ReviewStateStore(db);
        final l1 = await store.claim('p1');
        await store.save(l1, const ReviewPresentation(eventKey: 'timber/underhand'));
        final l2 = await store.claim('p2');
        await store.save(l2, const ReviewPresentation(eventKey: 'timber/underhand'));

        await db.deleteProject('p1');

        expect(await db.loadProject('p1'), isNull);
        expect(await db.loadProject('p2'), isNotNull);
        final comps = await db.comparisonsForProfile('prof-1');
        expect(comps.map((c) => c.resultId), ['r2']);
        expect(await store.read('p1'), isNull);
        expect(await store.read('p2'), isNotNull);
      },
    );

    test(
      'renameProfile updates DB and rewrites owned zip preserving archive layout',
      () async {
        final profilesDir = await Directory(
          p.join(support.path, 'profiles'),
        ).create(recursive: true);
        final zipPath = p.join(profilesDir.path, 'nested_pkg.zip');
        final profile = makeProfile(coach: 'Old Coach');
        final archive = Archive()
          ..add(ArchiveFile.directory('nested/'))
          ..add(
            ArchiveFile.bytes(
              'nested/profile.json',
              utf8.encode(jsonEncode(profile.toJson())),
            ),
          )
          ..add(
            ArchiveFile.bytes(
              'nested/specialist_patches/p.patch',
              utf8.encode('patch-body'),
            ),
          )
          ..add(
            ArchiveFile.bytes(
              'nested/carne_asada/notes.json',
              utf8.encode('{"ok":true}'),
            ),
          );
        await File(zipPath).writeAsBytes(ZipEncoder().encode(archive));
        await db.saveProfile(await readProfilePackage(zipPath), zipPath);

        await db.renameProfile('prof-1', 1, '  New Coach  ');

        final rows = await db.allProfiles();
        expect(rows.single.coachName, 'New Coach');
        final meta = await readProfilePackage(zipPath);
        expect(meta.coachName, 'New Coach');
        final decoded = ZipDecoder().decodeBytes(await File(zipPath).readAsBytes());
        final names = decoded.files.map((f) => f.name).toList();
        expect(
          names,
          containsAll([
            'nested/profile.json',
            'nested/specialist_patches/p.patch',
            'nested/carne_asada/notes.json',
          ]),
        );
      },
    );

    test(
      'deleteProfile removes DB row, comparisons, and unreferenced owned zip only',
      () async {
        final profilesDir = await Directory(
          p.join(support.path, 'profiles'),
        ).create(recursive: true);
        final ownedZip = await storeProfilePackage(
          makeProfile(id: 'prof-1', version: 1),
          profilesDir,
        );
        final externalZip = await storeProfilePackage(
          makeProfile(id: 'prof-2', version: 1),
          externalDir,
        );
        await db.saveProfile(await readProfilePackage(ownedZip), ownedZip);
        await db.saveProfile(
          await readProfilePackage(externalZip),
          externalZip,
        );
        await db.saveComparison(
          projectId: 'p1',
          result: makeComparison('r1', 'c1', profileId: 'prof-1', version: 1),
          at: now,
        );
        await db.saveComparison(
          projectId: 'p1',
          result: makeComparison('r2', 'c1', profileId: 'prof-2', version: 1),
          at: now,
        );

        await db.deleteProfile('prof-1', 1);
        expect(await File(ownedZip).exists(), isFalse);
        expect(await db.comparisonsForProfile('prof-1'), isEmpty);

        await db.deleteProfile('prof-2', 1);
        expect(await File(externalZip).exists(), isTrue);
        expect(await db.comparisonsForProfile('prof-2'), isEmpty);
        expect(await db.allProfiles(), isEmpty);
      },
    );
  });

  group('FootageLibraryScreen and LibraryScreen UI lifecycle', () {
    late Directory support;
    late AppDatabase db;
    late List<PackDefinition> packs;

    setUp(() async {
      support = await Directory.systemTemp.createTemp('sv-ui-lifecycle-');
      db = AppDatabase(
        NativeDatabase.memory(),
        StoredPaths(onIOS: false, supportDirectory: () async => support),
        () async => support,
      );
      packs = await loadPacks(rootBundle);
    });

    tearDown(() async {
      await db.close();
      if (await support.exists()) await support.delete(recursive: true);
    });

    Future<void> unmount(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(Duration.zero);
    }

    testWidgets(
      'FootageLibraryScreen renames and deletes reviews with orphan cleanup',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late String retainedClip;
        late String externalFile;
        await tester.runAsync(() async {
          final tempDir = await Directory(
            p.join(support.path, 'src'),
          ).create(recursive: true);
          final src = await File(
            p.join(tempDir.path, 'clip.mp4'),
          ).writeAsBytes([1, 2, 3]);
          externalFile = src.path;
          retainedClip = await retainPickedVideo(
            src.path,
            onIOS: true,
            supportDirectory: () async => support,
          );
          await db.saveProject(
            Project(
              projectId: 'proj-1',
              name: 'Morning Swing',
              clips: [
                Clip(
                  clipId: 'c1',
                  path: retainedClip,
                  displayName: 'clip.mp4',
                  addedAt: now,
                ),
              ],
            ),
          );
        });

        await tester.pumpWidget(
          MaterialApp(
            home: FootageLibraryScreen(
              db: db,
              packs: packs,
              playerFactory: FakeStagePlayer.new,
              supportDirectory: () async => support,
              toolsBuilder: (_) => LibraryScreen(db: db, packs: packs),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Morning Swing'), findsOneWidget);

        await tester.tap(find.byKey(const Key('project-menu-proj-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('rename-project-proj-1')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('rename-project-input')),
          'Evening Swing',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('rename-project-save')));
        await tester.pumpAndSettle();

        expect(find.text('Evening Swing'), findsOneWidget);
        expect(
          (await tester.runAsync(() => db.loadProject('proj-1')))!.name,
          'Evening Swing',
        );

        await tester.tap(find.byKey(const Key('project-menu-proj-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('delete-project-proj-1')));
        await tester.pumpAndSettle();
        expect(find.text('Delete "Evening Swing"?'), findsOneWidget);
        expect(
          find.text('Original videos on your device are not deleted.'),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('delete-project-confirm')));
        final deleteDeadline = DateTime.now().add(const Duration(seconds: 5));
        while ((await tester.runAsync(() => File(retainedClip).exists())) ==
            true) {
          if (DateTime.now().isAfter(deleteDeadline)) {
            fail('Orphaned clip was not pruned in time');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(find.text('Add a clip to start'), findsOneWidget);
        expect(await tester.runAsync(() => db.loadProject('proj-1')), isNull);
        expect(
          await tester.runAsync(() => File(retainedClip).exists()),
          isFalse,
        );
        expect(
          await tester.runAsync(() => File(externalFile).exists()),
          isTrue,
        );

        await unmount(tester);
      },
    );

    testWidgets(
      'FootageLibraryScreen and LibraryScreen show provisional badge on springboard',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            home: FootageLibraryScreen(
              db: db,
              packs: packs,
              playerFactory: FakeStagePlayer.new,
              supportDirectory: () async => support,
              toolsBuilder: (_) => LibraryScreen(db: db, packs: packs),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('event-picker')));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('event-timber/springboard')),
            matching: find.byKey(const Key('provisional-badge')),
          ),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('event-timber/underhand')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('library-tools')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('event-picker')));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('event-timber/springboard')),
            matching: find.byKey(const Key('provisional-badge')),
          ),
          findsOneWidget,
        );

        await unmount(tester);
      },
    );

    testWidgets(
      'LibraryScreen is deduplicated and supports profile rename and delete',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late String zipPath;
        await tester.runAsync(() async {
          await db.saveProject(
            const Project(projectId: 'proj-1', name: 'Existing Review'),
          );
          final profilesDir = Directory(p.join(support.path, 'profiles'));
          zipPath = await storeProfilePackage(
            makeProfile(id: 'prof-1', version: 1, coach: 'Coach One'),
            profilesDir,
          );
          await db.saveProfile(await readProfilePackage(zipPath), zipPath);
        });

        await tester.pumpWidget(
          MaterialApp(
            home: LibraryScreen(db: db, packs: packs),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Reviews'), findsNothing);
        expect(find.text('Existing Review'), findsNothing);
        expect(find.byKey(const Key('open-workspace')), findsNothing);
        expect(find.textContaining('side by side'), findsNothing);
        expect(find.text('Coach One · v1'), findsOneWidget);

        await tester.tap(find.byKey(const Key('profile-menu-prof-1-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('rename-profile-prof-1-1')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('rename-profile-input')),
          'Coach Renamed',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('rename-profile-save')));
        final renameDeadline = DateTime.now().add(const Duration(seconds: 5));
        while (find.text('Coach Renamed · v1').evaluate().isEmpty) {
          if (DateTime.now().isAfter(renameDeadline)) {
            fail('Profile rename did not finish in time');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(find.text('Coach Renamed · v1'), findsOneWidget);

        await tester.tap(find.byKey(const Key('profile-menu-prof-1-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('delete-profile-prof-1-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('delete-profile-confirm')));
        final deleteDeadline = DateTime.now().add(const Duration(seconds: 5));
        while ((await tester.runAsync(() => File(zipPath).exists())) == true) {
          if (DateTime.now().isAfter(deleteDeadline)) {
            fail('Owned profile zip was not deleted in time');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }
        await tester.pumpAndSettle();

        expect(find.text('Coach Renamed · v1'), findsNothing);
        expect(find.text('No profiles yet'), findsOneWidget);
        expect(await tester.runAsync(() => File(zipPath).exists()), isFalse);

        await unmount(tester);
      },
    );
  });
}
