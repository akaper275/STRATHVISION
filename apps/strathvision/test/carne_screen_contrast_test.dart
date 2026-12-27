import 'dart:convert';

import 'package:analysis_engine/analysis_engine.dart';
import 'package:crypto/crypto.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:strathvision/design/sv_theme.dart';
import 'package:strathvision/packs/pack_registry.dart';
import 'package:strathvision/packs/placeholder_pack.dart';
import 'package:strathvision/profiles/clip_probe.dart';
import 'package:strathvision/profiles/profile_package.dart';
import 'package:strathvision/screens/carne_screen.dart';
import 'package:strathvision/screens/workbench_screen.dart';
import 'package:strathvision/workbench/carne_controller.dart';
import 'package:strathvision/workbench/workbench_controller.dart';
import 'package:strathvision/workspace/project.dart';

double _contrastRatio(Color a, Color b) {
  final l1 = a.computeLuminance();
  final l2 = b.computeLuminance();
  final lighter = l1 > l2 ? l1 : l2;
  final darker = l1 > l2 ? l2 : l1;
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late PackInfo info;
  late Profile coach;
  final now = DateTime.utc(2026, 11, 4);

  setUpAll(() async {
    final packs = await loadPacks(rootBundle);
    info = activePack(packs, 'timber/underhand');
    final builder = ProfileBuilder(
      engine: AnalysisEngine(
        pack: info.analysisPack,
        pose: const StubPoseEstimator(styleSeed: 42),
      ),
    );
    final clips = await Future.wait([
      for (var i = 0; i < 15; i++)
        builder.evaluate(
          ClipSource(
            clipId: 'ref-$i',
            path: '/r',
            durationMs: 6000,
            fps: 30,
          ),
          displayName: 'r$i',
        ),
    ]);
    final fitted = (builder.build(
      coachName: 'Coach',
      clips: clips,
      newProfileId: 'prof-1',
      now: now,
    ) as BuildReady).profile;
    final m = fitted.metrics['entry_slope']!;
    coach = Profile.fromJson({
      ...fitted.toJson(),
      'metrics': {
        ...fitted.toJson()['metrics'] as Map,
        'entry_slope': ProfileMetric(
          center: m.center + 3,
          spread: m.spread,
          weight: m.weight,
          unit: m.unit,
          phase: m.phase,
        ).toJson(),
      },
    });
  });

  test('SvTheme primaryContainer contrasts meet WCAG AA in light and dark', () {
    for (final theme in [SvTheme.light(), SvTheme.dark()]) {
      final scheme = theme.colorScheme;
      expect(
        _contrastRatio(scheme.onPrimaryContainer, scheme.primaryContainer),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrastRatio(scheme.primary, scheme.primaryContainer),
        greaterThanOrEqualTo(4.5),
      );
    }
  });

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';

    testWidgets('WorkbenchScreen accepted patch card has >=4.5:1 text contrast ($mode)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final c = WorkbenchController(
        pack: info.analysisPack,
        bundle: ProfileBundle(profile: coach, patchFiles: const {}),
        probe: (_) async => const ClipInfo(durationMs: 6000, fps: 30),
        analyze: (clip, reference, patches) => AnalysisEngine(
          pack: info.analysisPack,
          pose: const StubPoseEstimator(styleSeed: 42),
          heads: applyPatches(headsFor(info.analysisPack), patches),
        ).analyzeDetailed(clip, reference: reference),
        write: (_, _) async => '/store/v2.zip',
        clock: () => now,
        clipId: (path) => 'ref-${path.replaceAll(RegExp(r'[^0-9]'), '')}',
      );
      addTearDown(c.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? SvTheme.dark() : SvTheme.light(),
          home: WorkbenchScreen(
            controller: c,
            title: 'Coach · v1',
            pickClips: () async => [
              for (var i = 0; i < 15; i++) '/coach/swing_$i.mp4',
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('add-probe-clips')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('run-harness')));
      await tester.pumpAndSettle();

      final card = find.byKey(const Key('patch-accepted'));
      expect(card, findsOneWidget);
      final bg = (tester.widget<Container>(card).decoration! as BoxDecoration)
          .color!;
      final texts = tester.widgetList<Text>(
        find.descendant(of: card, matching: find.byType(Text)),
      );
      expect(texts, isNotEmpty);
      for (final t in texts) {
        expect(
          _contrastRatio(t.style!.color!, bg),
          greaterThanOrEqualTo(4.5),
          reason: 'Text "${t.data}" failed contrast on $mode primaryContainer',
        );
      }
    });

    testWidgets('CarneScreen hover drop-zone controls have >=4.5:1 contrast ($mode)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final c = CarneController(
        pack: info.analysisPack,
        attributes: [...info.topAttributes, ...info.moreAttributes],
        bundle: ProfileBundle(profile: coach, patchFiles: const {}),
        probe: (_) async => const ClipInfo(durationMs: 60000, fps: 30),
        analyze: (clip) => AnalysisEngine(
          pack: info.analysisPack,
          pose: const StubPoseEstimator(styleSeed: 7, confidence: 0.85),
        ).analyzeStrokes(clip),
        marks: (_) async => const [],
        write: (_, _, _) async => '/store/v2.zip',
        fingerprint: (p) async => sha256.convert(utf8.encode(p)).toString(),
        clock: () => now,
      );
      addTearDown(c.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? SvTheme.dark() : SvTheme.light(),
          home: CarneScreen(controller: c, title: 'Coach · v1'),
        ),
      );
      await tester.pumpAndSettle();

      final dropTarget = tester.widget<DropTarget>(find.byType(DropTarget));
      dropTarget.onDragEntered!(
        DropEventDetails(
          localPosition: Offset.zero,
          globalPosition: Offset.zero,
        ),
      );
      await tester.pumpAndSettle();

      final zone = tester.widget<AnimatedContainer>(
        find.byKey(const Key('drop-zone')),
      );
      final bg = (zone.decoration! as BoxDecoration).color!;
      final theme = dark ? SvTheme.dark() : SvTheme.light();
      expect(bg, theme.colorScheme.primaryContainer);

      final icon = tester.widget<Icon>(
        find.descendant(
          of: find.byKey(const Key('drop-zone')),
          matching: find.byIcon(Icons.local_fire_department_outlined),
        ),
      );
      expect(
        _contrastRatio(icon.color!, bg),
        greaterThanOrEqualTo(4.5),
      );

      for (final label in [
        'Feed CARNE ASADA',
        'Clips, packages, voice notes, text notes',
      ]) {
        final text = tester.widget<Text>(find.text(label));
        expect(
          _contrastRatio(text.style!.color!, bg),
          greaterThanOrEqualTo(4.5),
          reason: '"$label" failed contrast on $mode hover drop-zone',
        );
      }

      final chooseBtn = tester.widget<OutlinedButton>(
        find.byKey(const Key('choose-files')),
      );
      final fg = chooseBtn.style!.foregroundColor!.resolve(<WidgetState>{})!;
      expect(_contrastRatio(fg, bg), greaterThanOrEqualTo(4.5));
    });
  }

  testWidgets('CarneScreen shows Undo edits to change hint when edits lock controls', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final c = CarneController(
      pack: info.analysisPack,
      attributes: [...info.topAttributes, ...info.moreAttributes],
      bundle: ProfileBundle(profile: coach, patchFiles: const {}),
      probe: (_) async => const ClipInfo(durationMs: 60000, fps: 30),
      analyze: (clip) => AnalysisEngine(
        pack: info.analysisPack,
        pose: const StubPoseEstimator(styleSeed: 7, confidence: 0.85),
      ).analyzeStrokes(clip),
      marks: (_) async => [
        for (var t = 0; t < 60000; t += 500)
          Mark(
            markId: 'm$t',
            clipId: 'c',
            timeMs: t,
            attribute: 'Slope',
            label: MarkLabel.green,
            author: MarkAuthor.athlete,
            createdAt: now,
          ),
      ],
      write: (_, _, _) async => '/store/v2.zip',
      fingerprint: (p) async => sha256.convert(utf8.encode(p)).toString(),
      clock: () => now,
    );
    addTearDown(c.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: SvTheme.light(),
        home: CarneScreen(
          controller: c,
          title: 'Coach · v1',
          pickFiles: () async => ['/feed/a.mp4', '/feed/b.mp4', '/feed/c.mp4'],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('locked-settings-hint')), findsNothing);

    await tester.tap(find.byKey(const Key('choose-files')));
    await tester.pumpAndSettle();

    expect(c.session.edits, isNotEmpty);
    expect(c.canChangeSettings, isFalse);
    expect(find.byKey(const Key('locked-settings-hint')), findsOneWidget);
    expect(find.text('Undo edits to change'), findsOneWidget);

    while (c.session.edits.isNotEmpty) {
      await tester.tap(find.byKey(const Key('undo-edit')));
      await tester.pumpAndSettle();
    }
    expect(c.canChangeSettings, isTrue);
    expect(find.byKey(const Key('locked-settings-hint')), findsNothing);
  });
}
