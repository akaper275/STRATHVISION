import 'dart:async';

import 'package:analysis_engine/analysis_engine.dart' show PhaseSpan;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:strathvision/data/database.dart';
import 'package:strathvision/screens/review_tools.dart';
import 'package:strathvision/screens/workspace_widgets.dart';
import 'package:strathvision/vision/pose_math.dart';
import 'package:strathvision/workspace/project.dart';
import 'package:strathvision/workspace/review_geometry.dart';
import 'package:strathvision/workspace/review_presentation.dart';
import 'package:strathvision/workspace/workspace_controller.dart';

import 'support/fake_stage_player.dart';
import 'workspace_controller_test.dart' show MemoryStore;

Duration ms(int value) => Duration(milliseconds: value);

void main() {
  late AppDatabase database;
  late FakeStagePlayer reference, subject;
  late WorkspaceController controller;
  late Map<String, String> signatures;
  const project = Project(projectId: 'review', name: 'Footage review');
  const a = 'reference.mp4', b = 'subject.mp4';
  const points = [VideoPoint(.2, .3), VideoPoint(.7, .6)];
  final midpoint = const Duration(seconds: 1);

  WorkspaceController session(
    Project project, {
    ReviewPresentation presentation = const ReviewPresentation(),
    ProjectStore? store,
  }) {
    reference = FakeStagePlayer(clipDuration: ms(4000));
    subject = FakeStagePlayer(clipDuration: ms(2000));
    return WorkspaceController(
      project: project,
      store: store ?? database,
      playerA: reference,
      playerB: subject,
      presentation: presentation,
      driftCheckInterval: const Duration(seconds: 10),
      sourceSignature: (path) async => signatures[path],
    );
  }

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    signatures = {a: 'ref-1', b: 'subject-1'};
    controller = session(project);
  });

  tearDown(() async {
    controller.dispose();
    await reference.dispose();
    await subject.dispose();
    await database.close();
  });

  Future<void> align({required int atA, required int atB}) async {
    await controller.loadClip(Stage.a, a);
    await controller.loadClip(Stage.b, b);
    await controller.scrub(Stage.a, ms(atA));
    await controller.scrub(Stage.b, ms(atB));
    await controller.setSyncPoint();
  }

  Future<void> reopen({
    ReviewPresentation presentation = const ReviewPresentation(),
  }) async {
    controller.dispose();
    await reference.dispose();
    await subject.dispose();
    controller = session(
      (await database.loadProject(project.projectId))!,
      presentation: presentation,
    );
    await controller.restore();
  }

  test('loop wraps linked clocks at end plus offset and clears', () async {
    await align(atA: 900, atB: 300);
    expect(controller.linkedRange!.start, ms(600));
    expect(controller.linkedRange!.end, ms(2600));
    await controller.setLoop(ms(800), ms(1100));
    await controller.setRate(.5);
    await controller.scrub(Stage.a, ms(2000));
    expect(
      reference.position,
      ms(2000),
    ); // Paused seek can compare outside the loop.
    await controller.play();
    expect(reference.position, ms(800));
    expect(subject.position, ms(200));

    reference.advance(ms(620));
    await Future<void>.delayed(Duration.zero);
    expect(reference.position, ms(800));
    expect(subject.position, ms(200));
    expect(reference.playing && subject.playing, isTrue);
    expect(subject.rate, .5);

    await controller.pause();
    reference.advance(ms(620));
    expect(reference.position, ms(800));
    await controller.clearLoop();
    expect(controller.activeLoop, isNull);
    await controller.play();
    reference.advance(ms(800));
    expect(reference.position, ms(1200));
  });

  test(
    'loop requires common bounds and matching pair, offset and source',
    () async {
      await align(atA: 100, atB: 600);
      expect(controller.linkedRange!.start, Duration.zero);
      expect(controller.linkedRange!.end, ms(1500));
      await controller.setLoop(ms(500), ms(1600));
      expect(controller.activeLoop, isNull);
      await controller.setLoop(ms(100), ms(1500));
      expect(controller.activeLoop!.end, ms(1500));

      await controller.setLocked(false);
      expect(controller.activeLoop, isNull);
      await controller.setLocked(true);
      expect(controller.activeLoop!.start, ms(100));
      await controller.adjustOffset(ms(33));
      expect(controller.sync!.offsetMs, 533);
      expect(controller.activeLoop, isNull);
      await controller.setLoop(ms(100), ms(200));
      await controller.swapStages();
      expect(controller.sync!.offsetMs, -533);
      expect(controller.activeLoop, isNull);
    },
  );

  test(
    'loop and per-source framing round-trip through lease and revalidate',
    () async {
      await align(atA: 400, atB: 700);
      await controller.setLoop(ms(500), ms(1500));
      await controller.setView(
        Stage.b,
        const ReviewView(scale: 2, panX: .3, panY: -.15),
      );
      controller.setZoomLinked(true);
      await controller.setView(Stage.a, const ReviewView(scale: 2));
      expect(controller.viewFor(Stage.b).scale, 4);
      expect(controller.viewFor(Stage.b).panX, .3);
      await controller.setSplitFraction(.6);
      await controller.setControlsPinned(true);

      final store = ReviewStateStore(database);
      final lease = await store.claim(project.projectId);
      await store.save(
        lease,
        ReviewPresentation(
          loop: controller.savedLoop,
          views: controller.savedViews,
          splitFraction: controller.splitFraction,
          controlsPinned: controller.controlsPinned,
        ),
      );
      final persisted = (await store.read(project.projectId))!;
      await reopen(presentation: persisted);
      expect(controller.activeLoop!.start, ms(500));
      expect(controller.viewFor(Stage.b).scale, 4);
      expect(controller.viewFor(Stage.b).panY, -.15);
      expect(controller.splitFraction, .6);
      expect(controller.controlsPinned, true);

      signatures[b] = 'subject-replaced';
      await reopen(presentation: persisted);
      expect(controller.activeLoop, isNull);
      expect(controller.viewFor(Stage.b).scale, 1);
      expect(controller.viewFor(Stage.a).scale, 2);
      await controller.resetView(Stage.a);
      expect(controller.viewFor(Stage.a).scale, 1);
    },
  );

  test(
    'undo removes saved visual annotations without changing grades',
    () async {
      await align(atA: 1000, atB: 1000);
      final id = controller.clipOn(Stage.b)!.clipId;
      await controller.draw(
        Stage.b,
        DrawingKind.arrow,
        points,
        clipId: id,
        time: midpoint,
      );
      final drawing = controller.drawingsFor(Stage.b).single;
      expect(drawing.clipId, id);
      expect(drawing.frameDuration, const Duration(microseconds: 33333));
      expect(controller.drawingsFor(Stage.a), isEmpty);
      expect(controller.project.marks, isEmpty);

      await controller.scrub(Stage.b, ms(1040));
      expect(controller.drawingsFor(Stage.b), isEmpty);
      await controller.toggleMirrorB();
      await controller.setView(Stage.b, const ReviewView(scale: 2));
      await controller.annotate('Keep the review note');
      await reopen();
      await controller.scrub(Stage.b, midpoint);
      expect(controller.mirrorB, isTrue);
      expect(controller.drawingsFor(Stage.b).single.points.first.x, .2);

      // The original drawing can be undone after the session history has reset.
      expect(controller.canUndo, isFalse);
      expect(controller.canUndoDrawing(Stage.b), isTrue);
      expect(controller.canUndoDrawing(Stage.a), isFalse);
      await controller.annotate('A new note');
      await controller.undoDrawing(Stage.b);
      expect(controller.drawingsFor(Stage.b), isEmpty);
      expect(controller.project.annotations, hasLength(2));
      await controller.undo();
      expect(
        controller.project.annotations.single.text,
        'Keep the review note',
      );
      expect(controller.project.visualAnnotations, isEmpty);
      final saved = (await database.loadProject(project.projectId))!;
      expect(saved.visualAnnotations, isEmpty);
      expect(saved.marks, isEmpty);
      expect(drawing.annotationId, isNotEmpty);

      await controller.draw(
        Stage.b,
        DrawingKind.line,
        points,
        clipId: id,
        time: midpoint,
      );
      signatures[b] = 'subject-replaced';
      await reopen();
      await controller.scrub(Stage.b, midpoint);
      expect(controller.drawingsFor(Stage.b), isEmpty);
      expect(controller.canUndoDrawing(Stage.b), isFalse);
      expect(controller.project.visualAnnotations, hasLength(1));
    },
  );

  test('a review can restore two different playheads for one source', () {
    const saved = ReviewPresentation(
      positions: {'same': 900, 'old': 1500},
      signatures: {'same': 'revision', 'old': 'legacy'},
      playheads: {
        'a': SavedPlayhead('same', 'revision', 300),
        'b': SavedPlayhead('same', 'revision', 900),
      },
    );
    final restored = ReviewPresentation.fromJson(saved.toJson());
    expect(restored.playheadFor('a', 'same')!.timeMs, 300);
    expect(restored.playheadFor('b', 'same')!.timeMs, 900);
    expect(restored.playheadFor('a', 'old')!.timeMs, 1500);
  });

  test('legacy records default to fit and keep annotations and grades', () {
    final old = const ReviewPresentation().toJson()
      ..remove('split_fraction')
      ..remove('controls_pinned')
      ..remove('source_views');
    final restored = ReviewPresentation.fromJson(old);
    expect(restored.splitFraction, .5);
    expect(restored.controlsPinned, false);
    expect(restored.views, isEmpty);
    expect(restored.loop, isNull);
    expect(Project.fromJson(project.toJson()).visualAnnotations, isEmpty);
  });

  test(
    'landscape and portrait projection round trips with mirror and zoom',
    () {
      const p = VideoPoint(.31, .62);
      for (final (size, aspect) in [
        (const Size(400, 200), 16 / 9),
        (const Size(180, 320), 9 / 16),
      ]) {
        final projection = ReviewVideoProjection(
          size,
          aspect,
          const ReviewView(scale: 2, panX: .2, panY: -.2),
          mirror: true,
        );
        final placed = projection.toSource(projection.toStage(p))!;
        expect(placed.x, closeTo(p.x, 1e-8));
        expect(placed.y, closeTo(p.y, 1e-8));
        expect(
          projection.toStage(const VideoPoint(0, 0)).dx,
          projection.image.right,
        );
      }
      final fit = ReviewVideoProjection(
        const Size(400, 200),
        .5,
        const ReviewView(),
        mirror: false,
      );
      expect(fit.toSource(const Offset(20, 40)), isNull);
      expect(fit.toSource(const Offset(200, 100))!.x, .5);
    },
  );

  testWidgets('zoomed pan uses the initial point before drag recognition', (
    tester,
  ) async {
    controller.dispose();
    await reference.dispose();
    await subject.dispose();
    controller = session(project, store: MemoryStore());
    await controller.loadClip(Stage.a, a);
    await controller.setView(Stage.a, const ReviewView(scale: 2));
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 400,
            height: 300,
            child: ReviewStageVideo(
              controller: controller,
              stage: Stage.a,
              tool: ReviewTool.zoom,
              onSelected: () {},
              run: (operation) => unawaited(operation()),
            ),
          ),
        ),
      ),
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(ReviewStageVideo)),
    );
    await gesture.moveBy(const Offset(60, -42));
    await gesture.up();
    await tester.pump();
    final view = controller.viewFor(Stage.a);
    expect(view.panX, closeTo(60 / 400, .001));
    expect(view.panY, closeTo(-42 / 225, .001));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  });

  testWidgets('pencil draws a line on the mirrored subject image', (
    tester,
  ) async {
    controller.dispose();
    await reference.dispose();
    await subject.dispose();
    controller = session(project, store: MemoryStore());
    await align(atA: 1000, atB: 1000);
    await controller.toggleMirrorB();
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 400,
            height: 300,
            child: ReviewStageVideo(
              controller: controller,
              stage: Stage.b,
              tool: ReviewTool.line,
              onSelected: () => controller.setActiveStage(Stage.b),
              run: (operation) {
                unawaited(operation());
              },
            ),
          ),
        ),
      ),
    );
    expect(controller.playing, isFalse);
    expect(subject.position, midpoint);
    final origin = tester.getTopLeft(find.byType(ReviewStageVideo));
    await tester.tapAt(origin + const Offset(80, 105));
    await tester.pump();
    expect(controller.activeStage, Stage.b);
    await tester.tapAt(origin + const Offset(320, 195));
    await tester.pump();
    final drawing = controller.drawingsFor(Stage.b).single;
    expect(drawing.points.first.x, closeTo(.8, .001));
    expect(drawing.points.first.y, closeTo(.3, .001));
    expect(drawing.points.last.x, closeTo(.2, .001));
    expect(drawing.points.last.y, closeTo(.7, .001));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  });

  test(
    'WorkspaceController annotationsFor, updateAnnotation, deleteAnnotation, and undo',
    () async {
      await controller.loadClip(Stage.a, a);
      await controller.scrub(Stage.a, ms(1500));
      await controller.annotate('late note');
      await controller.scrub(Stage.a, ms(400));
      await controller.annotate('early note');

      final list = controller.annotationsFor(Stage.a);
      expect(list.map((e) => e.text), ['early note', 'late note']);

      // Empty updates or unknown IDs are no-ops.
      await controller.updateAnnotation(list.first.annotationId, '   ');
      await controller.updateAnnotation('missing-id', 'ignored');
      expect(controller.annotationsFor(Stage.a).first.text, 'early note');

      await controller.updateAnnotation(list.first.annotationId, 'edited note');
      expect(controller.annotationsFor(Stage.a).first.text, 'edited note');

      await controller.deleteAnnotation(list.last.annotationId);
      expect(controller.annotationsFor(Stage.a).map((e) => e.text), [
        'edited note',
      ]);

      await controller.undo();
      expect(controller.annotationsFor(Stage.a).map((e) => e.text), [
        'edited note',
        'late note',
      ]);
    },
  );

  test('angle drawing helper measures vertex degrees accurately', () {
    final projection = ReviewVideoProjection(
      const Size(400, 400),
      1.0,
      const ReviewView(),
      mirror: false,
    );
    final deg = measureDrawingAngleDegrees(
      const [VideoPoint(.2, .2), VideoPoint(.2, .6), VideoPoint(.6, .6)],
      projection,
    );
    expect(deg, closeTo(90.0, 1e-6));
  });

  testWidgets('ReviewStageVideo supports direct pinch zoom and reset pill', (
    tester,
  ) async {
    controller.dispose();
    await reference.dispose();
    await subject.dispose();
    controller = session(project, store: MemoryStore());
    await controller.loadClip(Stage.a, a);

    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 400,
            height: 300,
            child: ListenableBuilder(
              listenable: controller,
              builder: (context, _) => ReviewStageVideo(
                controller: controller,
                stage: Stage.a,
                tool: null,
                onSelected: () {},
                run: (operation) => unawaited(operation()),
              ),
            ),
          ),
        ),
      ),
    );

    final center = tester.getCenter(find.byType(ReviewStageVideo));
    final g1 = await tester.startGesture(center - const Offset(30, 0));
    final g2 = await tester.startGesture(center + const Offset(30, 0));
    await g1.moveBy(const Offset(-45, 0));
    await g2.moveBy(const Offset(45, 0));
    await g1.up();
    await g2.up();
    await tester.pumpAndSettle();

    expect(controller.viewFor(Stage.a).scale, greaterThan(1.5));
    expect(find.byKey(const Key('reset-zoom-a')), findsOneWidget);

    await tester.tap(find.byKey(const Key('reset-zoom-a')));
    await tester.pumpAndSettle();
    expect(controller.viewFor(Stage.a).scale, 1.0);
    expect(find.byKey(const Key('reset-zoom-a')), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  });

  testWidgets('ReviewStageVideo toggles skeleton and grip-proxy overlay', (
    tester,
  ) async {
    controller.dispose();
    await reference.dispose();
    await subject.dispose();
    controller = session(project, store: MemoryStore());
    await controller.loadClip(Stage.a, a);
    await controller.scrub(Stage.a, ms(1000));

    final xy = List<double>.filled(66, 0);
    // Nose (0), shoulders (11,12), elbows (13,14), wrists (15,16), hips (23,24)
    void setPt(int idx, double x, double y) {
      xy[idx * 2] = x;
      xy[idx * 2 + 1] = y;
    }

    setPt(0, 320, 80);
    setPt(11, 290, 140);
    setPt(12, 350, 140);
    setPt(13, 270, 200);
    setPt(14, 370, 200);
    setPt(15, 295, 240);
    setPt(16, 345, 240);
    setPt(23, 295, 260);
    setPt(24, 345, 260);

    final landmarks = [
      PoseLandmarkFrame(frame: 30, xy: xy, width: 640, height: 360),
    ];

    Widget buildStage(bool showOverlay) => MaterialApp(
      home: Center(
        child: SizedBox(
          width: 400,
          height: 300,
          child: ReviewStageVideo(
            controller: controller,
            stage: Stage.a,
            tool: null,
            onSelected: () {},
            run: (operation) => unawaited(operation()),
            poseLandmarks: landmarks,
            showPoseOverlay: showOverlay,
            fps: 30,
          ),
        ),
      ),
    );

    await tester.pumpWidget(buildStage(false));
    expect(find.byKey(const Key('pose-overlay-a')), findsNothing);

    await tester.pumpWidget(buildStage(true));
    expect(find.byKey(const Key('pose-overlay-a')), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  });

  testWidgets('Timeline renders note cues, phase spans, and dropout spans', (
    tester,
  ) async {
    Duration? scrubbed;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Timeline(
            label: 'Reference',
            position: const Duration(seconds: 5),
            duration: const Duration(seconds: 10),
            marks: const [],
            annotations: [
              Annotation(
                annotationId: 'n1',
                clipId: 'c1',
                timeMs: 2500,
                text: 'note',
                createdAt: DateTime(2026),
              ),
            ],
            phaseSpans: const {
              'phase_1': PhaseSpan(startFrame: 30, endFrame: 90, confidence: 0.9),
            },
            dropoutSpans: const [(startFrame: 120, endFrame: 150)],
            fps: 30,
            onScrub: (d) => scrubbed = d,
          ),
        ),
      ),
    );

    expect(find.byKey(const Key('fine-scrub')), findsOneWidget);
    await tester.tap(find.byKey(const Key('fine-scrub')));
    await tester.pumpAndSettle();

    final slider = tester.getRect(find.byType(Slider));
    await tester.tapAt(Offset(slider.right - 20, slider.center.dy));
    await tester.pumpAndSettle();
    expect(scrubbed, isNotNull);
    expect(scrubbed!.inMilliseconds, lessThanOrEqualTo(7000));
    expect(scrubbed!.inMilliseconds, greaterThan(5000));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  });
}
