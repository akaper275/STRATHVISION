import 'dart:async';

import 'package:analysis_engine/analysis_engine.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:strathvision/analysis/analysis_controller.dart';
import 'package:strathvision/data/database.dart';
import 'package:strathvision/main.dart';
import 'package:strathvision/packs/pack_registry.dart';
import 'package:strathvision/packs/placeholder_pack.dart';
import 'package:strathvision/screens/review_tools.dart';
import 'package:strathvision/screens/workspace_route.dart';
import 'package:strathvision/screens/workspace_screen.dart';
import 'package:strathvision/screens/workspace_widgets.dart';
import 'package:strathvision/workspace/project.dart';
import 'package:strathvision/workspace/workspace_controller.dart';

import 'support/fake_stage_player.dart';

class _MemoryStore implements ProjectStore {
  @override
  Future<void> saveProject(Project project) async {}
}

class _VariableFpsPlayer extends FakeStagePlayer {
  _VariableFpsPlayer(this._fps);
  final double _fps;

  @override
  Future<double> frameRate() async => _fps;
}

/// Phase 2 acceptance through the real UI: load two clips, align, play locked
/// at 0.25x, mark, leave, re-open — sync, rate, and marks are intact.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase db;
  late List<FakeStagePlayer> players;
  late List<String> clipQueue;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    players = [];
    clipQueue = [];
  });
  tearDown(() => db.close());

  Future<void> pumpApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(
      () => db.setSetting(AppDatabase.activeEventKey, placeholderPack.key),
    );
    await tester.pumpWidget(
      StrathvisionApp(
        db: db,
        packs: [placeholderDefinition],
        sourceSignature: (path) async => 'test:$path',
        pickClip: () async => clipQueue.isEmpty ? null : clipQueue.removeAt(0),
        playerFactory: () {
          final p = FakeStagePlayer();
          players.add(p);
          return p;
        },
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.ensureVisible(find.byKey(Key(key)));
    await tester.tap(find.byKey(Key(key)));
    await tester.pumpAndSettle();
  }

  Future<void> chooseTool(WidgetTester tester, String key) async {
    await tap(tester, 'review-tools');
    await tap(tester, key);
  }

  Future<void> align(WidgetTester tester) async {
    await chooseTool(tester, 'align');
    expect(find.byKey(const Key('timeline-A')), findsOneWidget);
    await tap(tester, 'align-next');
    expect(find.byKey(const Key('timeline-B')), findsOneWidget);
    await tap(tester, 'set-sync');
    expect(find.byKey(const Key('timeline-linked')), findsOneWidget);
    expect(find.byKey(const Key('timeline-A')), findsNothing);
    expect(find.byKey(const Key('timeline-B')), findsNothing);
  }

  Future<void> unmountApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  }

  testWidgets('align, play locked at 0.25x, mark, re-open with sync intact', (
    tester,
  ) async {
    await pumpApp(tester);
    clipQueue.add('/clips/coach.mp4');
    await tap(tester, 'open-workspace');
    final a = players[0], b = players[1];

    // Load both stages. Advanced controls appear only once there are two clips.
    expect(find.byKey(const Key('set-sync')), findsNothing);
    clipQueue.add('/clips/athlete.mp4');
    await tap(tester, 'load-B');
    expect(find.byTooltip('Not linked · Align'), findsOneWidget);
    expect(find.textContaining('coach'), findsWidgets);
    expect(find.textContaining('athlete'), findsWidgets);

    // Align the two observed playheads to store the offset.
    a.jumpTo(const Duration(milliseconds: 500));
    b.jumpTo(const Duration(milliseconds: 2000));
    await align(tester);
    expect(find.text('Linked · B +1.50 s'), findsOneWidget);

    // 0.25x, play locked.
    await tap(tester, 'rate');
    await tap(tester, 'rate-0.25');
    await tester.pumpAndSettle();
    expect(a.rate, 0.25);
    expect(b.rate, 0.25);
    await tester.tap(find.byKey(const Key('play')));
    await tester.pump();
    expect(a.playing && b.playing, isTrue);
    await tester.tap(find.byKey(const Key('play')));
    await tester.pump();
    expect(a.playing || b.playing, isFalse);

    // Frame step the locked pair.
    await tap(tester, 'step-forward');
    expect(b.position - a.position, const Duration(milliseconds: 1500));

    // Mirror B keeps sync.
    await chooseTool(tester, 'mirror');
    expect(find.byKey(const Key('fake-video-mirrored')), findsOneWidget);
    expect(find.text('Linked · B +1.50 s'), findsOneWidget);

    // Red/green on the selected attribute.
    expect(find.byKey(const Key('mark-green')), findsNothing);
    await chooseTool(tester, 'mark-mode');
    await tap(tester, 'attr-Path');
    await tap(tester, 'mark-green');
    await tap(tester, 'mark-red');
    var saved = (await db.select(db.projectRows).get()).single;
    expect(saved.json, contains('"label":"green"'));
    expect(saved.json, contains('"attribute":"Path"'));

    // Undo removes the red mark.
    await chooseTool(tester, 'undo');
    saved = (await db.select(db.projectRows).get()).single;
    expect(saved.json, isNot(contains('"label":"red"')));

    // Leave and re-open the project from the Library.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(a.disposed && b.disposed, isTrue);
    await tester.tap(find.byKey(Key('project-${saved.projectId}')));
    await tester.pumpAndSettle();

    final a2 = players[2], b2 = players[3];
    expect(a2.openedPath, '/clips/coach.mp4');
    expect(b2.openedPath, '/clips/athlete.mp4');
    expect(find.text('Linked · B +1.50 s'), findsOneWidget);
    expect(a2.rate, 0.25);
    expect(find.byKey(const Key('fake-video-mirrored')), findsOneWidget);

    // Locked scrub still holds the offset after re-open.
    a2.jumpTo(const Duration(seconds: 3));
    await tap(tester, 'step-forward');
    expect(b2.position - a2.position, const Duration(milliseconds: 1500));

    final reopened = Project.fromJson(
      (await db.loadProject(saved.projectId))!.toJson(),
    );
    expect(reopened.marks.single.label, MarkLabel.green);

    await unmountApp(tester);
  });

  testWidgets('Clear sync returns to independent seeking', (tester) async {
    await pumpApp(tester);
    clipQueue.addAll(['/clips/one.mp4', '/clips/two.mp4']);
    await tap(tester, 'open-workspace');
    await tap(tester, 'load-B');
    await align(tester);
    expect(find.byKey(const Key('lock')), findsOneWidget);
    await chooseTool(tester, 'clear-sync');
    expect(find.byTooltip('Not linked · Align'), findsOneWidget);
    expect(find.byKey(const Key('timeline-linked')), findsNothing);
    expect(find.byKey(const Key('seek-a')), findsOneWidget);
    expect(find.byKey(const Key('seek-b')), findsOneWidget);
    await unmountApp(tester);
  });

  testWidgets('swap keeps the pair locked with the offset reversed', (
    tester,
  ) async {
    await pumpApp(tester);
    clipQueue.addAll(['/clips/one.mp4', '/clips/two.mp4']);
    await tap(tester, 'open-workspace');
    final a = players[0], b = players[1];
    await tap(tester, 'load-B');
    b.jumpTo(const Duration(milliseconds: 750));
    await align(tester);
    await chooseTool(tester, 'swap');
    expect(find.text('Linked · B −0.75 s'), findsOneWidget);
    expect(a.openedPath, '/clips/two.mp4');
    expect(b.openedPath, '/clips/one.mp4');
    await unmountApp(tester);
  });

  testWidgets('divider, inspection, and watching preserve the two stages', (
    tester,
  ) async {
    await pumpApp(tester);
    clipQueue.addAll(['/clips/coach.mp4', '/clips/athlete.mp4']);
    await tap(tester, 'open-workspace');
    await tap(tester, 'load-B');
    final reference = find.byKey(const Key('stage-A'));
    final subject = find.byKey(const Key('stage-B'));
    expect(
      tester.getRect(reference).bottom,
      lessThan(tester.getRect(subject).top),
    );
    final initialHeight = tester.getSize(reference).height;
    await tester.drag(
      find.byKey(const Key('stage-divider')),
      const Offset(0, 90),
    );
    await tester.pumpAndSettle();
    final changedHeight = tester.getSize(reference).height;
    expect(changedHeight, greaterThan(initialHeight));
    players[1].jumpTo(const Duration(milliseconds: 1500));
    await tester.tap(reference);
    await tester.pump(const Duration(milliseconds: 55));
    await tester.tap(reference);
    await tester.pumpAndSettle();
    expect(subject, findsNothing);
    expect(players[1].position.inMilliseconds, 1500);
    await tap(tester, 'return-to-stack');
    expect(tester.getSize(reference).height, changedHeight);
    expect(subject, findsOneWidget);

    await tap(tester, 'play');
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const Key('show-review-controls')), findsOneWidget);
    await tester.tap(reference);
    await tester.pump();
    expect(find.byKey(const Key('show-review-controls')), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('show-review-controls')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('show-review-controls')), findsNothing);
    await chooseTool(tester, 'pin-controls');
    await tester.pump(const Duration(seconds: 3));
    expect(find.byKey(const Key('show-review-controls')), findsNothing);
    await tap(tester, 'play');
    await unmountApp(tester);
  });

  testWidgets('offset and loop controls use the linked playback range', (
    tester,
  ) async {
    await pumpApp(tester);
    clipQueue.addAll(['/clips/reference.mp4', '/clips/subject.mp4']);
    await tap(tester, 'open-workspace');
    await tap(tester, 'load-B');
    players[1].jumpTo(const Duration(milliseconds: 500));
    await align(tester);

    await chooseTool(tester, 'fine-offset');
    await tap(tester, 'offset-later');
    expect(find.text('Linked · B +0.51 s'), findsOneWidget);

    await chooseTool(tester, 'loop-edit');
    await tap(tester, 'set-loop');
    final handles = find.byKey(const Key('loop-handles'));
    var range = tester.widget<RangeSlider>(handles);
    expect(range.max, 19490);
    expect(range.values, const RangeValues(0, 19490));
    final rect = tester.getRect(handles);
    await tester.dragFrom(
      Offset(rect.right - 24, rect.center.dy),
      const Offset(-240, 0),
    );
    await tester.pumpAndSettle();
    range = tester.widget<RangeSlider>(handles);
    expect(range.values.end, lessThan(range.max));
    await tap(tester, 'clear-loop');
    expect(
      tester.widget<RangeSlider>(handles).values,
      const RangeValues(0, 19490),
    );
    await unmountApp(tester);
  });

  testWidgets('two quick drawing taps do not open inspection', (tester) async {
    await pumpApp(tester);
    clipQueue.addAll(['/clips/reference.mp4', '/clips/subject.mp4']);
    await tap(tester, 'open-workspace');
    await tap(tester, 'load-B');
    await chooseTool(tester, 'pencil');
    await tester.tap(find.byTooltip('Draw line'));
    await tester.pumpAndSettle();
    final video = find.descendant(
      of: find.byKey(const Key('stage-B')),
      matching: find.byKey(const Key('fake-video')),
    );
    final center = tester.getCenter(video);
    await tester.tapAt(center - const Offset(18, 12));
    await tester.pump(const Duration(milliseconds: 55));
    await tester.tapAt(center + const Offset(18, 12));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('stage-A')), findsOneWidget);
    final review = tester.widget<WorkspaceScreen>(find.byType(WorkspaceScreen));
    expect(review.controller.project.visualAnnotations, hasLength(1));
    await unmountApp(tester);
  });

  testWidgets('annotation is saved at the current position', (tester) async {
    await pumpApp(tester);
    clipQueue.add('/clips/one.mp4');
    await tap(tester, 'open-workspace');
    players[0].jumpTo(const Duration(milliseconds: 1200));
    await chooseTool(tester, 'annotate');
    await tester.enterText(find.byKey(const Key('annotation-text')), 'early');
    await tap(tester, 'annotation-save');
    final row = (await db.select(db.projectRows).get()).single;
    final project = Project.fromJson(
      (await db.loadProject(row.projectId))!.toJson(),
    );
    expect(project.annotations.single.text, 'early');
    expect(project.annotations.single.timeMs, 1200);
    await unmountApp(tester);
  });

  testWidgets('notes sheet views, jumps, edits, deletes, and updates live', (
    tester,
  ) async {
    await pumpApp(tester);
    clipQueue.add('/clips/one.mp4');
    await tap(tester, 'open-workspace');
    players[0].jumpTo(const Duration(milliseconds: 1200));
    await tap(tester, 'quick-annotate');
    await tester.enterText(
      find.byKey(const Key('annotation-text')),
      'first note',
    );
    await tap(tester, 'annotation-save');

    players[0].jumpTo(const Duration(milliseconds: 3500));
    await tap(tester, 'quick-annotate');
    await tester.enterText(
      find.byKey(const Key('annotation-text')),
      'second note',
    );
    await tap(tester, 'annotation-save');

    await tap(tester, 'quick-notes');
    expect(find.byKey(const Key('notes-sheet')), findsOneWidget);
    expect(find.text('first note'), findsOneWidget);
    expect(find.text('second note'), findsOneWidget);

    var row = (await db.select(db.projectRows).get()).single;
    var project = Project.fromJson(
      (await db.loadProject(row.projectId))!.toJson(),
    );
    final firstId = project.annotations
        .firstWhere((a) => a.text == 'first note')
        .annotationId;
    final secondId = project.annotations
        .firstWhere((a) => a.text == 'second note')
        .annotationId;

    // Edit updates the open sheet immediately via ListenableBuilder.
    await tap(tester, 'edit-note-$firstId');
    expect(find.text('first note'), findsWidgets);
    await tester.enterText(
      find.byKey(const Key('annotation-text')),
      'updated note',
    );
    await tap(tester, 'annotation-save');
    expect(find.text('updated note'), findsOneWidget);
    expect(find.text('first note'), findsNothing);

    // Delete removes immediately from the open sheet and persists.
    await tap(tester, 'delete-note-$firstId');
    expect(find.text('updated note'), findsNothing);

    // Tap remaining note jumps playhead to 3500ms and closes the sheet.
    players[0].jumpTo(Duration.zero);
    await tap(tester, 'note-$secondId');
    expect(find.byKey(const Key('notes-sheet')), findsNothing);
    expect(players[0].position, const Duration(milliseconds: 3500));

    row = (await db.select(db.projectRows).get()).single;
    project = Project.fromJson(
      (await db.loadProject(row.projectId))!.toJson(),
    );
    expect(project.annotations.single.text, 'second note');
    await unmountApp(tester);
  });

  testWidgets('active-stage badge, quick tools, and fine scrub work cleanly', (
    tester,
  ) async {
    await pumpApp(tester);
    clipQueue.addAll(['/clips/a.mp4', '/clips/b.mp4']);
    await tap(tester, 'open-workspace');
    await tap(tester, 'load-B');

    expect(find.byKey(const Key('active-badge-b')), findsOneWidget);
    expect(find.byKey(const Key('active-badge-a')), findsNothing);
    await tester.tap(find.byKey(const Key('stage-A')));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('active-badge-a')), findsOneWidget);
    expect(find.byKey(const Key('active-badge-b')), findsNothing);

    // Quick dock tools meet 48px minimum touch target.
    for (final k in const [
      'quick-draw',
      'quick-zoom',
      'quick-grade',
      'quick-annotate',
      'quick-notes',
    ]) {
      final size = tester.getSize(find.byKey(Key(k)));
      expect(size.shortestSide, greaterThanOrEqualTo(48));
    }

    // Fine scrub restricts slider scrubbing to ±2s around the anchor.
    players[0].jumpTo(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    await tap(tester, 'fine-scrub');
    final slider = find.descendant(
      of: find.byKey(const Key('timeline-A')),
      matching: find.byType(Slider),
    );
    final box = tester.getRect(slider);
    await tester.tapAt(Offset(box.right - 20, box.center.dy));
    await tester.pumpAndSettle();
    expect(players[0].position.inMilliseconds, lessThanOrEqualTo(12000));
    expect(players[0].position.inMilliseconds, greaterThan(10000));
    await unmountApp(tester);
  });

  testWidgets(
    'unconfirmed Just video Analyze and Grade a moment confirm in one step and show Provisional badge',
    (tester) async {
      final packs = await tester.runAsync(() => loadPacks(rootBundle));
      tester.view.physicalSize = const Size(1600, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var analyzed = 0;
      await tester.pumpWidget(
        StrathvisionApp(
          db: db,
          packs: packs!,
          sourceSignature: (path) async => 'test:$path',
          pickClip: () async => '/clips/just_video.mp4',
          playerFactory: () {
            final p = FakeStagePlayer();
            players.add(p);
            return p;
          },
          analysisRunner: (clip, patches, reference) {
            analyzed++;
            return AnalysisEngine(
              pack: activePack(packs, 'timber/underhand').analysisPack,
            ).analyzeDetailed(clip);
          },
        ),
      );
      await tester.pumpAndSettle();

      // Home starts in "Just video" mode (unconfirmed).
      expect(find.text('Just video'), findsOneWidget);
      await tap(tester, 'open-workspace');

      // Analyze button is visible even before an event is confirmed.
      expect(find.byKey(const Key('analyze')), findsOneWidget);
      await tap(tester, 'analyze');

      // Event chooser opens with Provisional badge on Springboard.
      expect(find.byKey(const Key('provisional-badge')), findsOneWidget);
      await tap(tester, 'review-event-timber/underhand');

      // Choosing the event immediately runs analysis without a second tap.
      expect(analyzed, 1);
      expect(find.byKey(const Key('analysis-panel')), findsOneWidget);
      await tap(tester, 'analysis-close');

      // Leave and start a second unconfirmed "Just video" review to test Grade.
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tap(tester, 'event-picker');
      await tester.ensureVisible(find.text('Just video').last);
      await tester.tap(find.text('Just video').last);
      await tester.pumpAndSettle();
      await tap(tester, 'open-workspace');

      await tap(tester, 'review-tools');
      await tap(tester, 'mark-mode');
      await tap(tester, 'review-event-timber/underhand');

      // Grading bar opens immediately in one step without re-opening menu.
      expect(find.byKey(const Key('mark-green')), findsOneWidget);
      await unmountApp(tester);
    },
  );

  testWidgets('mixed-FPS stages pass per-clip FPS to ReviewStageVideo and Timeline', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final a = _VariableFpsPlayer(30);
    final b = _VariableFpsPlayer(60);
    final controller = WorkspaceController(
      project: const Project(projectId: 'mix', name: 'Mixed FPS'),
      store: _MemoryStore(),
      playerA: a,
      playerB: b,
      attributes: placeholderPack.topAttributes,
    );
    await controller.loadClip(Stage.a, '/clips/fps30.mp4');
    await controller.loadClip(Stage.b, '/clips/fps60.mp4');

    final analysis = AnalysisController(
      workspace: controller,
      pack: placeholderPack.analysisPack,
      run: (clip, patches, reference) => AnalysisEngine(
        pack: placeholderPack.analysisPack,
      ).analyzeDetailed(clip),
    );
    addTearDown(() async {
      analysis.dispose();
      controller.dispose();
      await a.dispose();
      await b.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: WorkspaceScreen(controller: controller, analysis: analysis),
      ),
    );
    await tester.pumpAndSettle();

    // Analyze Stage A (30 fps), then switch to Stage B (60 fps) and analyze.
    controller.setActiveStage(Stage.a);
    await analysis.analyze();
    controller.setActiveStage(Stage.b);
    await analysis.analyze();
    await tester.pumpAndSettle();
    await tap(tester, 'analysis-close');

    // With Stage B (60 fps) active, Stage A video still receives 30 fps.
    final stageAVideo = tester.widget<ReviewStageVideo>(
      find.descendant(
        of: find.byKey(const Key('stage-A')),
        matching: find.byType(ReviewStageVideo),
      ),
    );
    final stageBVideo = tester.widget<ReviewStageVideo>(
      find.descendant(
        of: find.byKey(const Key('stage-B')),
        matching: find.byType(ReviewStageVideo),
      ),
    );
    expect(stageAVideo.fps, 30);
    expect(stageBVideo.fps, 60);

    // Switch active stage to A (30 fps); Stage B video still keeps 60 fps.
    controller.setActiveStage(Stage.a);
    await tester.pumpAndSettle();
    final stageBVideoAfter = tester.widget<ReviewStageVideo>(
      find.descendant(
        of: find.byKey(const Key('stage-B')),
        matching: find.byType(ReviewStageVideo),
      ),
    );
    expect(stageBVideoAfter.fps, 60);
    expect(
      tester.widget<Timeline>(find.byKey(const Key('timeline-A'))).fps,
      30,
    );

    // Linked timeline uses Stage A's FPS (30) even when Stage B (60) is active.
    await controller.setSyncPoint();
    controller.setActiveStage(Stage.b);
    await tester.pumpAndSettle();
    expect(
      tester.widget<Timeline>(find.byKey(const Key('timeline-linked'))).fps,
      30,
    );

    await unmountApp(tester);
  });

  testWidgets('disposing WorkspaceRoute while _chooseEvent awaits _saving does not throw', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final packs = await tester.runAsync(() => loadPacks(rootBundle));
    var allowDelayedSave = false;
    Completer<String?>? saveGate;

    await tester.pumpWidget(
      MaterialApp(
        home: WorkspaceRoute(
          db: db,
          project: const Project(projectId: 'dispose-race', name: 'Race'),
          pack: placeholderPack,
          availablePacks: packs!,
          initialClipPath: '/clips/race.mp4',
          initialEventConfirmed: false,
          playerFactory: FakeStagePlayer.new,
          sourceSignature: (path) async {
            if (allowDelayedSave) {
              saveGate ??= Completer<String?>();
              return saveGate!.future;
            }
            return 'sig:$path';
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Trigger a debounced save whose sourceSignature blocks on saveGate.
    allowDelayedSave = true;
    await tap(tester, 'step-forward');
    await tester.pump(const Duration(milliseconds: 600));
    expect(saveGate, isNotNull);

    // Open event chooser and pick an event; _chooseEvent now awaits _saving.
    await tap(tester, 'analyze');
    await tap(tester, 'review-event-timber/underhand');

    // Unmount/dispose the route while _saving is still in-flight.
    await unmountApp(tester);

    // Completing _saving after dispose must not call setState or leak errors.
    saveGate!.complete('sig:/clips/race.mp4');
    await tester.pump(Duration.zero);
    expect(tester.takeException(), isNull);
  });
}
