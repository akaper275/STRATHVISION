import 'package:analysis_engine/analysis_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:strathvision/analysis/analysis_controller.dart';
import 'package:strathvision/packs/placeholder_pack.dart';
import 'package:strathvision/screens/analysis_panel.dart';
import 'package:strathvision/screens/athlete_picker.dart';
import 'package:strathvision/vision/athlete.dart';
import 'package:strathvision/vision/athlete_choices.dart';
import 'package:strathvision/vision/person_detector.dart';
import 'package:strathvision/vision/pose_service.dart';
import 'package:strathvision/workspace/project.dart';
import 'package:strathvision/workspace/workspace_controller.dart';

import 'support/fake_stage_player.dart';

class _Store implements ProjectStore {
  Project? saved;
  @override
  Future<void> saveProject(Project project) async => saved = project;
}

/// Two people in the offered frame: spectator left, selected athlete right.
const spectator = PersonBox(0.05, 0.2, 0.35, 0.9, 0.8);
const chopper = PersonBox(0.55, 0.1, 0.95, 0.95, 0.7);

void main() {
  late _Store store;
  late WorkspaceController ws;
  late AthleteChoices athletes;
  late AnalysisController analysis;
  late List<AthleteTarget?> runTargets;
  late List<int> loadedTurns;

  Future<PeopleFrame?> loadPeople(ClipSource clip, int frame, int turns) async {
    loadedTurns.add(turns);
    return PeopleFrame(
      rgba: Uint8List(40 * 80 * 4)..fillRange(0, 40 * 80 * 4, 128),
      width: 80,
      height: 40,
      people: turns == 0 ? const [spectator, chopper] : const [],
    );
  }

  setUp(() async {
    store = _Store();
    runTargets = [];
    loadedTurns = [];
    ws = WorkspaceController(
      project: Project(projectId: 'p', name: 'p', clips: [
        Clip(clipId: 'c1', path: '/clip.mov', displayName: 'clip', addedAt: DateTime.utc(2026, 11, 4)),
      ]),
      store: store,
      playerA: FakeStagePlayer(),
      playerB: FakeStagePlayer(),
    );
    await ws.loadClip(Stage.a, '/clip.mov');
    athletes = AthleteChoices(
      targetFor: (id) {
        final json = ws.athleteFor(id);
        return json == null ? null : AthleteTarget.fromJson(json);
      },
      loadPeople: loadPeople,
    );
    final pack = placeholderPack.analysisPack;
    analysis = AnalysisController(
      workspace: ws,
      pack: pack,
      athletes: athletes,
      run: (clip, patches, reference) async {
        final target = athletes.targetFor(clip.clipId);
        runTargets.add(target);
        athletes.record(clip, AthleteTrack(
          track: const PoseTrack(fps: 30, frames: []),
          target: target ?? const AthleteTarget(quarterTurns: 0, frame: 12, x: 0.2, y: 0.55),
          ambiguous: target == null,
          orientationSure: true,
          candidatesFrame: 12,
          candidates: const [spectator, chopper],
        ));
        return AnalysisEngine(pack: pack).analyzeDetailed(clip);
      },
    );
  });
  tearDown(() async {
    analysis.dispose();
    athletes.dispose();
    ws.dispose();
    await ws.player(Stage.a).dispose();
    await ws.player(Stage.b).dispose();
  });

  Future<void> pumpPanel(WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(Duration.zero);
    });
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: ListenableBuilder(
        listenable: analysis,
        builder: (_, _) => SizedBox(width: 520, height: 900,
          child: AnalysisPanel(analysis: analysis, pack: placeholderPack)),
      )),
    ));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
  }

  testWidgets('unsure pick asks; tapping the chopper re-measures them and is saved', (tester) async {
    await pumpPanel(tester);
    await tester.runAsync(analysis.analyze);
    await tester.pump();
    expect(find.byKey(const Key('athlete-question')), findsOneWidget);
    await tester.tap(find.byKey(const Key('athlete-ask')));
    await tester.pump();
    await settle(tester);
    expect(find.byKey(const Key('athlete-picker')), findsOneWidget);
    expect(find.text('Who is the athlete?'), findsOneWidget);
    expect(find.text('2 people found. Tap one.'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const Key('athlete-confirm'))).onPressed, isNull);
    final image = tester.getRect(find.byKey(const Key('athlete-picker-image')));
    await tester.tapAt(Offset(image.left + image.width * 0.75, image.top + image.height * 0.5));
    await tester.pump();
    expect(find.text('Selected.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('athlete-confirm')));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    final saved = AthleteTarget.fromJson(store.saved!.clipById(ws.clipOn(Stage.a)!.clipId)!.athlete!);
    expect(saved, AthleteTarget(quarterTurns: 0, frame: 12, x: chopper.cx, y: chopper.cy));
    expect(runTargets.last, saved);
    expect(find.byKey(const Key('athlete-question')), findsNothing);
    expect(find.text('Measuring the person you chose.'), findsOneWidget);
  });

  testWidgets('a sideways picture can be turned; back to automatic clears the choice', (tester) async {
    // The ordered save queue was created in asynchronous setUp, outside the
    // widget test's simulated clock. Run this setup write on the real clock.
    await tester.runAsync(() => ws.setAthlete(ws.clipOn(Stage.a)!.clipId,
      AthleteTarget(quarterTurns: 0, frame: 12, x: chopper.cx, y: chopper.cy).toJson()));
    await pumpPanel(tester);
    await tester.runAsync(analysis.analyze);
    await tester.pump();
    expect(find.text('Measuring the person you chose.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('athlete-wrong')));
    await tester.pump();
    await settle(tester);
    expect(find.text('Choose the athlete'), findsOneWidget);
    expect(find.text('Selected.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('athlete-turn-right')));
    await tester.pump();
    await settle(tester);
    expect(loadedTurns, [0, 1]);
    expect(find.text('Nobody found in this view.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('athlete-automatic')));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    expect(ws.athleteFor(ws.clipOn(Stage.a)!.clipId), isNull);
    expect(runTargets.last, isNull);
    expect(find.byKey(const Key('athlete-question')), findsOneWidget);
  });

  testWidgets('blurred swings: suggests filming at a higher frame rate', (tester) async {
    Future<void> show(int found, int measured) async {
      analysis.dispose();
      analysis = AnalysisController(
        workspace: ws,
        pack: placeholderPack.analysisPack,
        run: (clip, patches, reference) async => AnalysisDetail(
          AnalysisFailure(AnalysisError(ErrorCode.phaseDetectionFailed, 'None measured.', const {})),
          const {}, strokes: found, usableStrokes: measured),
      );
      await pumpPanel(tester);
      await tester.runAsync(analysis.analyze);
      await tester.pump();
    }
    await show(6, 1);
    expect(find.byKey(const Key('filming-tip')), findsOneWidget);
    expect(find.textContaining('1 of 6 swings could be measured'), findsOneWidget);
    await show(6, 5);
    expect(find.byKey(const Key('filming-tip')), findsNothing);
  });

  test('the frame-rate tip needs blur-like failures at a low frame rate', () {
    final out = AnalysisFailure(AnalysisError(ErrorCode.phaseDetectionFailed, 'x', const {}));
    expect(suggestHigherFrameRate(ClipAnalysis(outcome: out, strokes: 10, usableStrokes: 3), 30), isTrue);
    expect(suggestHigherFrameRate(ClipAnalysis(outcome: out, strokes: 10, usableStrokes: 3), 60), isFalse);
    expect(suggestHigherFrameRate(ClipAnalysis(outcome: out, strokes: 2, usableStrokes: 0), 30), isFalse);
    expect(suggestHigherFrameRate(ClipAnalysis(outcome: out, strokes: 10, usableStrokes: 6), 30), isFalse);
  });
  test('the athlete choice round-trips through the project JSON', () {
    final clip = Clip(clipId: 'c', path: '/p', displayName: 'd', addedAt: DateTime.utc(2026), athlete: const {'x': 0.5});
    expect(Clip.fromJson(clip.toJson()).athlete, {'x': 0.5});
    expect(Clip(clipId: 'c', path: '/p', displayName: 'd', addedAt: DateTime.utc(2026)).toJson(), isNot(contains('athlete')));
  });

  testWidgets('AthletePicker supports frame stepping, manual point fallback, and keyboard/semantic boxes', (tester) async {
    final loadedFrames = <int>[];
    AthleteChoice? result;
    const clip = ClipSource(clipId: 'c1', path: '/clip.mov', durationMs: 2000, fps: 30);
    final found = AthleteTrack(
      track: const PoseTrack(fps: 30, frames: []),
      target: null,
      ambiguous: true,
      orientationSure: true,
      candidatesFrame: 15,
      candidates: const [spectator, chopper],
    );

    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final semantics = tester.ensureSemantics();

    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: FilledButton(
            key: const Key('open'),
            onPressed: () async {
              result = await showAthletePicker(
                context,
                clip: clip,
                found: found,
                asking: true,
                load: (c, frame, turns) async {
                  loadedFrames.add(frame);
                  return PeopleFrame(
                    rgba: Uint8List(40 * 80 * 4)..fillRange(0, 40 * 80 * 4, 128),
                    width: 80,
                    height: 40,
                    // Frame 15 has two people; frame 30 has none (manual fallback).
                    people: frame == 15 ? const [spectator, chopper] : const [],
                  );
                },
              );
            },
            child: const Text('Open'),
          ),
        ),
      ),
    ));

    await tester.tap(find.byKey(const Key('open')));
    await tester.pump();
    await settle(tester);
    await tester.pumpAndSettle();

    expect(loadedFrames, [15]);
    expect(find.byKey(const Key('athlete-box-0')), findsOneWidget);
    expect(find.byKey(const Key('athlete-box-1')), findsOneWidget);
    expect(find.bySemanticsLabel('Person 1 of 2'), findsOneWidget);
    expect(find.bySemanticsLabel('Person 2 of 2'), findsOneWidget);

    // Keyboard arrow cycling selects box 0 then box 1.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(find.text('Selected.'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(find.text('Selected.'), findsOneWidget);

    // Step forward to frame 30 where detector finds nobody.
    await tester.tap(find.byKey(const Key('athlete-frame-next')));
    await tester.pump();
    await settle(tester);
    expect(loadedFrames, [15, 30]);
    expect(find.text('Nobody found in this view.'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const Key('athlete-confirm'))).onPressed, isNull);

    // Manual point fallback: tapping anywhere on the image enables confirm.
    final image = tester.getRect(find.byKey(const Key('athlete-picker-image')));
    await tester.tapAt(Offset(image.left + image.width * 0.4, image.top + image.height * 0.6));
    await tester.pump();
    expect(find.text('Manual point selected.'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const Key('athlete-confirm'))).onPressed, isNotNull);

    await tester.tap(find.byKey(const Key('athlete-confirm')));
    await tester.pumpAndSettle();

    expect(result, isA<FollowPerson>());
    final target = (result! as FollowPerson).target;
    expect(target.frame, 30);
    expect(target.x, closeTo(0.4, 0.02));
    expect(target.y, closeTo(0.6, 0.02));

    semantics.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  });

  testWidgets('AthletePicker recovers from load errors and fits 800x600 without overflow', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const clip = ClipSource(clipId: 'c1', path: '/clip.mov', durationMs: 2000, fps: 30);
    const found = AthleteTrack(
      track: PoseTrack(fps: 30, frames: []),
      target: null,
      ambiguous: false,
      orientationSure: true,
      candidatesFrame: 0,
      candidates: [],
    );

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: AthletePicker(
          clip: clip,
          found: found,
          load: (_, _, _) => Future<PeopleFrame?>.error(StateError('decode error')),
        ),
      ),
    ));
    await settle(tester);

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('This frame could not be shown.'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  });
}
