import 'dart:async';

import 'package:analysis_engine/analysis_engine.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../analysis/analysis_controller.dart';
import '../packs/placeholder_pack.dart';
import 'athlete_picker.dart';
import 'workspace_widgets.dart' show formatTime, stageName;

const _tabular = [FontFeature.tabularFigures()];

/// Analyze button for the workspace top bar. Shown only when the active
/// stage has a clip.
class AnalyzeButton extends StatelessWidget {
  const AnalyzeButton({super.key, required this.analysis});

  final AnalysisController analysis;

  @override
  Widget build(BuildContext context) {
    final onPressed = analysis.running ? null : analysis.analyze;
    final icon = analysis.running
        ? const SizedBox.square(
            dimension: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : const Icon(Icons.insights, size: 18);
    // Phones: icon only, so the top bar never overflows.
    if (MediaQuery.sizeOf(context).width < 600) {
      return IconButton.filledTonal(
        key: const Key('analyze'),
        tooltip: 'Analyze',
        onPressed: onPressed,
        icon: icon,
      );
    }
    return FilledButton.tonalIcon(
      key: const Key('analyze'),
      onPressed: onPressed,
      icon: icon,
      label: const Text('Analyze'),
    );
  }
}

/// "Compare with" picker. Lists ready profiles for this pack's event.
class _ProfileSelector extends StatelessWidget {
  const _ProfileSelector({required this.analysis});
  final AnalysisController analysis;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final choices = analysis.choices;
    final error = analysis.profileError;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 8, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (choices.isEmpty)
            Text(
              'Build or import a profile to compare against it.',
              key: const Key('no-profiles'),
              style: muted,
            ),
          Row(
            children: [
              Text('Profile', style: muted),
              const SizedBox(width: 8),
              Expanded(
                child: DropdownButton<String>(
                  key: const Key('profile-select'),
                  isExpanded: true,
                  isDense: true,
                  underline: const SizedBox.shrink(),
                  value: analysis.selectedProfile?.key ?? '',
                  items: [
                    const DropdownMenuItem(
                      value: '',
                      child: Text('Measurements only'),
                    ),
                    for (final c in choices)
                      DropdownMenuItem(
                        value: c.key,
                        child: Text(c.label, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: analysis.running
                      ? null
                      : (k) => analysis.selectProfile(
                          choices.where((c) => c.key == k).firstOrNull,
                        ),
                ),
              ),
            ],
          ),
          if (analysis.missingProfileKey != null)
            Text(
              'Saved profile ${analysis.missingProfileKey} is unavailable. Choose another explicitly; video review still works.',
              style: muted,
            ),
          if (error != null)
            Text(
              error.message,
              key: const Key('profile-error'),
              style: muted?.copyWith(color: theme.colorScheme.error),
            ),
        ],
      ),
    );
  }
}

/// Analysis output for the clip on the active stage: the style comparison
/// (Phase 5) when a profile is selected, then the raw measurements.
class AnalysisPanel extends StatefulWidget {
  const AnalysisPanel({
    super.key,
    required this.analysis,
    required this.pack,
    this.contextual = false,
    this.onSeek,
    this.onClose,
  });

  final AnalysisController analysis;
  final PackInfo pack;
  final bool contextual;
  final ValueChanged<Duration>? onSeek;
  final VoidCallback? onClose;

  @override
  State<AnalysisPanel> createState() => _AnalysisPanelState();
}

class _AnalysisPanelState extends State<AnalysisPanel> {
  bool _details = false;
  String? _evidenceSource;

  @override
  Widget build(BuildContext context) {
    final analysis = widget.analysis, pack = widget.pack;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final ws = analysis.workspace;
    final clip = ws.clipOn(ws.activeStage);
    final stage = stageName(ws.activeStage);
    final result = analysis.result;
    final details =
        !widget.contextual || (_details && _evidenceSource == clip?.clipId);
    final hasProfileIssue = clip != null &&
        !analysis.running &&
        (analysis.missingProfileKey != null || analysis.profileError != null);
    final hasLandmarks = clip != null &&
        !analysis.running &&
        analysis.landmarksFor(clip.clipId).isNotEmpty;

    final Widget body;
    if (clip == null) {
      body = const _Message(
        icon: Icons.movie_outlined,
        title: 'No clip on this stage',
        text: 'Add a clip, then tap Analyze.',
      );
    } else if (analysis.running) {
      body = _Running(analysis: analysis, clipId: clip.clipId);
    } else if (result == null) {
      body = const _Message(
        icon: Icons.insights,
        title: 'Not analyzed yet',
        text: 'Tap Analyze to measure this clip.',
      );
    } else {
      body = switch (result) {
        AnalysisSuccess(:final vector) =>
          details
              ? _Metrics(
                  vector: vector,
                  pack: pack,
                  fps: analysis.fps,
                  comparison: analysis.comparison,
                  profileLabel: analysis.selectedProfile?.label,
                  focus: analysis.analysis?.focus,
                )
              : _Observation(
                  vector: vector,
                  pack: pack,
                  fps: analysis.fps,
                  current: ws.player(ws.activeStage).position,
                  representative: (analysis.analysis?.usableStrokes ?? 0) > 1,
                  comparison: analysis.comparison,
                  profileLabel: analysis.selectedProfile?.label,
                  focus: analysis.analysis?.focus,
                  strokeDetails: analysis.analysis?.strokeDetails ?? const [],
                  onSeek: widget.onSeek,
                  onOpenComparison: () => setState(() {
                    _details = true;
                    _evidenceSource = clip.clipId;
                  }),
                ),
        AnalysisFailure(:final error) => _Failure(error: error),
      };
    }

    return Material(
      key: const Key('analysis-panel'),
      color: scheme.surfaceContainerLow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 2, 0),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Analysis', style: theme.textTheme.titleSmall),
                      if (clip != null)
                        Text(
                          '$stage · ${clip.displayName}',
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                if (clip != null && !analysis.running)
                  IconButton(
                    key: const Key('analysis-rerun'),
                    tooltip: result == null ? 'Analyze' : 'Analyze again',
                    onPressed: analysis.analyze,
                    icon: const Icon(Icons.refresh),
                  ),
                IconButton(
                  key: const Key('analysis-close'),
                  tooltip: 'Close analysis',
                  onPressed: widget.onClose ?? analysis.closePanel,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: EdgeInsets.zero,
              children: [
                if (pack.isProvisional)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
                    child: Row(
                      children: [
                        Container(
                          key: const Key('provisional-badge'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.secondaryContainer,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            'Provisional',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSecondaryContainer,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Provisional event rules — verify measurements on video',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (widget.contextual && clip != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      key: const Key('analysis-evidence'),
                      onPressed: () => setState(() {
                        _details = !details;
                        _evidenceSource = clip.clipId;
                      }),
                      icon: Icon(
                        details ? Icons.expand_less : Icons.expand_more,
                      ),
                      label: Text(
                        details
                            ? 'Back to observation'
                            : 'Evidence and settings',
                      ),
                    ),
                  ),
                if (hasProfileIssue)
                  _ProfileIssueBanner(
                    analysis: analysis,
                    onChooseProfile: analysis.choices.isEmpty
                        ? null
                        : () => setState(() {
                            _details = true;
                            _evidenceSource = clip.clipId;
                          }),
                  ),
                if (details && clip != null)
                  _ProfileSelector(analysis: analysis),
                if (hasLandmarks)
                  SwitchListTile(
                    key: const Key('toggle-pose-overlay'),
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                    title: const Text('Show body & grip overlay'),
                    value: analysis.showPoseOverlay,
                    onChanged: (_) => analysis.togglePoseOverlay(),
                  ),
                if (clip != null &&
                    analysis.athletes != null &&
                    !analysis.running &&
                    result != null)
                  _AthleteBar(analysis: analysis, clipId: clip.clipId),
                if (details)
                  if (analysis.analysis case final a?
                      when !analysis.running &&
                          suggestHigherFrameRate(a, analysis.fps))
                    _FilmingTip(measured: a.usableStrokes, found: a.strokes),
                const Divider(height: 1),
                body,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ProfileIssueBanner extends StatelessWidget {
  const _ProfileIssueBanner({
    required this.analysis,
    this.onChooseProfile,
  });

  final AnalysisController analysis;
  final VoidCallback? onChooseProfile;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final message = analysis.profileError?.message ??
        'Saved profile ${analysis.missingProfileKey} is unavailable.';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Material(
        key: const Key('profile-issue-banner'),
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.info_outline,
                    size: 18,
                    color: scheme.onErrorContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      message,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onErrorContainer,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  FilledButton.tonal(
                    key: const Key('measure-without-profile'),
                    onPressed: () {
                      unawaited(
                        analysis.selectProfile(null).then((_) => analysis.analyze()),
                      );
                    },
                    child: const Text('Measurements only'),
                  ),
                  if (onChooseProfile != null)
                    TextButton(
                      key: const Key('choose-other-profile'),
                      onPressed: onChooseProfile,
                      style: TextButton.styleFrom(
                        foregroundColor: scheme.onErrorContainer,
                      ),
                      child: const Text('Choose profile'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Observation extends StatefulWidget {
  const _Observation({
    required this.vector,
    required this.pack,
    required this.fps,
    required this.current,
    required this.representative,
    this.comparison,
    this.profileLabel,
    this.focus,
    this.strokeDetails = const [],
    this.onSeek,
    this.onOpenComparison,
  });

  final MetricVector vector;
  final PackInfo pack;
  final double fps;
  final Duration current;
  final bool representative;
  final ComparisonOutcome? comparison;
  final String? profileLabel;
  final String? focus;
  final List<StrokeDetail> strokeDetails;
  final ValueChanged<Duration>? onSeek;
  final VoidCallback? onOpenComparison;

  @override
  State<_Observation> createState() => _ObservationState();
}

class _ObservationState extends State<_Observation> {
  String? _phaseId;
  int _strokeIndex = 0;

  @override
  void initState() {
    super.initState();
    _initSelection();
  }

  @override
  void didUpdateWidget(_Observation oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.vector != widget.vector ||
        !listEquals(oldWidget.strokeDetails, widget.strokeDetails)) {
      _initSelection();
    }
  }

  void _initSelection() {
    if (widget.strokeDetails.isNotEmpty) {
      final firstUsable = widget.strokeDetails.indexWhere((s) => s.usable);
      _strokeIndex = firstUsable >= 0 ? firstUsable : 0;
    } else {
      _strokeIndex = 0;
    }
    _selectMoment();
  }

  Map<String, PhaseSpan> get _activePhases {
    if (widget.strokeDetails.isNotEmpty) {
      final stroke = widget.strokeDetails[
          _strokeIndex.clamp(0, widget.strokeDetails.length - 1)];
      if (stroke.detail.outcome case AnalysisSuccess(:final vector)) {
        return vector.phases;
      }
      return const {};
    }
    return widget.vector.phases;
  }

  void _selectMoment() {
    final phases = _activePhases;
    _phaseId = null;
    if (phases.isEmpty) return;
    var nearest = double.infinity;
    final frame = widget.current.inMicroseconds * widget.fps / 1000000;
    for (final phase in phases.entries) {
      final span = phase.value;
      final distance = (frame - frame.clamp(span.startFrame, span.endFrame))
          .abs();
      if (distance < nearest) {
        nearest = distance;
        _phaseId = phase.key;
      }
    }
  }

  void _selectStroke(int index) {
    final clamped = index.clamp(0, widget.strokeDetails.length - 1);
    setState(() {
      _strokeIndex = clamped;
      final phases = _activePhases;
      _phaseId = phases.isEmpty ? null : phases.keys.first;
    });
    final stroke = widget.strokeDetails[clamped];
    widget.onSeek?.call(
      Duration(milliseconds: (stroke.startFrame * 1000 / widget.fps).round()),
    );
  }

  String _issueLabel(StrokeIssue issue) => switch (issue) {
    StrokeIssue.noPhases => 'Phases unclear',
    StrokeIssue.weakPose => 'Weak body tracking',
    StrokeIssue.implementDropout => 'Implement lost',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final activePhases = _activePhases;
    final phaseIds = [
      for (final id in widget.pack.analysisPack.phases)
        if (activePhases.containsKey(id)) id,
      for (final id in activePhases.keys)
        if (!widget.pack.analysisPack.phases.contains(id)) id,
    ];
    final effectivePhaseId = activePhases.containsKey(_phaseId)
        ? _phaseId
        : phaseIds.firstOrNull;
    final phase = effectivePhaseId == null
        ? null
        : activePhases[effectivePhaseId];
    final stroke = widget.strokeDetails.isEmpty
        ? null
        : widget.strokeDetails[
              _strokeIndex.clamp(0, widget.strokeDetails.length - 1)];

    final start = phase == null
        ? null
        : Duration(milliseconds: (phase.startFrame * 1000 / widget.fps).round());
    final end = phase == null
        ? null
        : Duration(milliseconds: (phase.endFrame * 1000 / widget.fps).round());

    return Padding(
      key: const Key('analysis-observation'),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.comparison case ComparisonSuccess(:final result))
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: InkWell(
                key: const Key('observation-style-chip'),
                borderRadius: BorderRadius.circular(10),
                onTap: widget.onOpenComparison,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: () {
                    final isLowConf = result.isLowConfidenceScore ||
                        widget.vector.poseConfidenceSummary < lowConfidence;
                    final pct = '${(result.overallScore * 100).round()}%';
                    final label = widget.profileLabel;
                    return Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${isLowConf ? '~' : ''}$pct style match'
                                '${label != null && label.isNotEmpty ? ' · $label' : ''}',
                                style: theme.textTheme.labelLarge?.copyWith(
                                  fontFeatures: _tabular,
                                ),
                              ),
                              if (widget.focus != null)
                                Text(
                                  'Focus next: ${widget.focus}',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        if (isLowConf)
                          Container(
                            margin: const EdgeInsets.only(left: 8),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.secondaryContainer,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              'Low confidence',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSecondaryContainer,
                              ),
                            ),
                          ),
                        const SizedBox(width: 4),
                        const Icon(Icons.chevron_right, size: 18),
                      ],
                    );
                  }(),
                ),
              ),
            ),
          if (widget.strokeDetails.isNotEmpty && stroke != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                key: const Key('stroke-stepper'),
                children: [
                  IconButton(
                    key: const Key('stroke-prev'),
                    tooltip: 'Previous stroke',
                    onPressed: _strokeIndex > 0
                        ? () => _selectStroke(_strokeIndex - 1)
                        : null,
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Stroke ${_strokeIndex + 1} of ${widget.strokeDetails.length}',
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontFeatures: _tabular,
                          ),
                        ),
                        Text(
                          stroke.usable
                              ? 'Usable'
                              : stroke.issues.map(_issueLabel).join(' · '),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: stroke.usable
                                ? scheme.primary
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const Key('stroke-next'),
                    tooltip: 'Next stroke',
                    onPressed: _strokeIndex < widget.strokeDetails.length - 1
                        ? () => _selectStroke(_strokeIndex + 1)
                        : null,
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
            ),
          if (phaseIds.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: SingleChildScrollView(
                key: const Key('phase-tabs'),
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final id in phaseIds)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          key: Key('phase-tab-$id'),
                          label: Text(widget.pack.phaseLabel(id)),
                          selected: id == effectivePhaseId,
                          onSelected: (_) => setState(() => _phaseId = id),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          if (phase == null || start == null || end == null) ...[
            if (stroke != null) ...[
              Text(
                '${formatTime(Duration(milliseconds: (stroke.startFrame * 1000 / widget.fps).round()))}'
                ' – ${formatTime(Duration(milliseconds: (stroke.endFrame * 1000 / widget.fps).round()))}',
              ),
              if (widget.onSeek != null)
                TextButton.icon(
                  key: const Key('analysis-jump-to-moment'),
                  onPressed: () => widget.onSeek!(
                    Duration(
                      milliseconds: (stroke.startFrame * 1000 / widget.fps)
                          .round(),
                    ),
                  ),
                  icon: const Icon(Icons.play_circle_outline),
                  label: const Text('Go to this moment'),
                ),
            ],
            const Text('No timed observation is available for this selection.'),
          ] else ...[
            Text(
              widget.pack.phaseLabel(effectivePhaseId!),
              style: theme.textTheme.titleMedium,
            ),
            Text(
              '${formatTime(start)} – ${formatTime(end)}'
              '${widget.representative && stroke == null ? ' · Representative stroke' : ''}',
            ),
            if (widget.onSeek != null)
              TextButton.icon(
                key: const Key('analysis-jump-to-moment'),
                onPressed: () => widget.onSeek!(start),
                icon: const Icon(Icons.play_circle_outline),
                label: const Text('Go to this moment'),
              ),
            ExpansionTile(
              key: const Key('observation-evidence'),
              tilePadding: EdgeInsets.zero,
              title: const Text('Timing evidence'),
              children: [
                ListTile(
                  title: Text('Frames ${phase.startFrame}–${phase.endFrame}'),
                  subtitle: Text(
                    'Phase detection confidence ${(phase.confidence * 100).round()}%',
                  ),
                ),
                if (widget.representative)
                  const ListTile(
                    subtitle: Text(
                      'Timing comes from one representative stroke. Clip measurements summarize the usable strokes.',
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Who was measured, with a way to correct it; asks when the automatic
/// pick was unsure.
class _AthleteBar extends StatelessWidget {
  const _AthleteBar({required this.analysis, required this.clipId});
  final AnalysisController analysis;
  final String clipId;

  Future<void> _pick(BuildContext context, {required bool asking}) async {
    final athletes = analysis.athletes!;
    final found = athletes.found(clipId), source = athletes.source(clipId);
    if (found == null || source == null) return;
    final choice = await showAthletePicker(
      context,
      clip: source,
      found: found,
      asking: asking,
      load: athletes.loadPeople,
    );
    switch (choice) {
      case FollowPerson(:final target):
        await analysis.chooseAthlete(target);
      case FollowAutomatic():
        await analysis.chooseAthlete(null);
      case null:
        break;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: analysis.athletes!,
    builder: (context, _) {
      final athletes = analysis.athletes!;
      final found = athletes.found(clipId);
      if (found == null) return const SizedBox.shrink();
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      final chosen = athletes.targetFor(clipId) != null;
      if (athletes.needsChoice(clipId) || found.target == null) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: Material(
            key: const Key('athlete-question'),
            color: scheme.tertiaryContainer,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
              child: Row(
                children: [
                  Icon(
                    Icons.groups_outlined,
                    color: scheme.onTertiaryContainer,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      found.target == null
                          ? 'Nobody could be followed automatically. Pick the athlete to measure.'
                          : 'More than one person is moving. Check that the right person was measured.',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: scheme.onTertiaryContainer,
                      ),
                    ),
                  ),
                  FilledButton.tonal(
                    key: const Key('athlete-ask'),
                    onPressed: () => _pick(context, asking: true),
                    child: const Text('Pick athlete'),
                  ),
                ],
              ),
            ),
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 8, 4),
        child: Row(
          children: [
            Icon(
              Icons.person_search_outlined,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                chosen
                    ? 'Measuring the person you chose.'
                    : 'Measuring the person picked automatically.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            TextButton(
              key: const Key('athlete-wrong'),
              onPressed: () => _pick(context, asking: false),
              child: Text(
                found.orientationSure
                    ? 'Wrong person?'
                    : 'Wrong person or sideways?',
              ),
            ),
          ],
        ),
      );
    },
  );
}

/// Most swings could not be measured: say how to film them sharper.
class _FilmingTip extends StatelessWidget {
  const _FilmingTip({required this.measured, required this.found});
  final int measured, found;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      key: const Key('filming-tip'),
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.videocam_outlined,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '$measured of $found swings could be measured; fast swings blur at this frame rate. '
              'Film at 60 frames per second for sharper swings (in the camera\'s video settings).',
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Running extends StatelessWidget {
  const _Running({required this.analysis, required this.clipId});

  final AnalysisController analysis;
  final String clipId;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double?>(
    valueListenable: analysis.progress,
    builder: (context, p, _) => Column(
      key: const Key('analysis-running'),
      children: [
        LinearProgressIndicator(value: p),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  p == null
                      ? 'Analyzing…'
                      : 'Tracking the body… ${(p * 100).round()}%',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
              OutlinedButton(
                key: const Key('analysis-cancel'),
                onPressed: () => analysis.cancel(clipId),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

class _Message extends StatelessWidget {
  const _Message({required this.icon, required this.title, required this.text});

  final IconData icon;
  final String title;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 32, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(title, style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              text,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Failure extends StatelessWidget {
  const _Failure({required this.error});

  final AnalysisError error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ListView(
      key: const Key('analysis-error'),
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            Icon(Icons.info_outline, color: scheme.error),
            const SizedBox(width: 8),
            Expanded(
              child: Text(error.message, style: theme.textTheme.bodyLarge),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Text(
          error.errorCode,
          style: theme.textTheme.labelSmall?.copyWith(
            color: scheme.onSurfaceVariant,
            letterSpacing: 0.6,
          ),
        ),
        for (final e in error.details.entries)
          Text(
            '${e.key}: ${e.value}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              fontFeatures: _tabular,
            ),
          ),
        const SizedBox(height: 16),
        Text(
          'Review tools keep working without analysis.',
          style: theme.textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _Metrics extends StatelessWidget {
  const _Metrics({
    required this.vector,
    required this.pack,
    required this.fps,
    this.comparison,
    this.profileLabel,
    this.focus,
  });

  final MetricVector vector;
  final PackInfo pack;
  final double fps;
  final ComparisonOutcome? comparison;
  final String? profileLabel;
  final String? focus;

  String _units(String key) {
    for (final m in pack.analysisPack.metrics) {
      if (m.key == key) return m.unit;
    }
    return '';
  }

  String _time(int frame) => '${(frame / fps).toStringAsFixed(2)} s';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
      fontFeatures: _tabular,
    );
    final figures = theme.textTheme.bodyMedium?.copyWith(
      fontFeatures: _tabular,
      fontWeight: FontWeight.w600,
    );

    Widget section(String title) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
      child: Text(
        title.toUpperCase(),
        style: theme.textTheme.labelSmall?.copyWith(
          color: scheme.onSurfaceVariant,
          letterSpacing: 0.8,
        ),
      ),
    );

    return ListView(
      key: const Key('analysis-metrics'),
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        if (comparison case final c?)
          switch (c) {
            ComparisonSuccess(:final result) => _Comparison(
              result: result,
              pack: pack,
              profileLabel: profileLabel ?? '',
              focus: focus,
              poseConfidenceSummary: vector.poseConfidenceSummary,
            ),
            ComparisonFailure(:final error) => Padding(
              key: const Key('comparison-error'),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Row(
                children: [
                  Icon(Icons.info_outline, color: scheme.error, size: 18),
                  const SizedBox(width: 8),
                  Expanded(child: Text(error.message)),
                  Text(error.errorCode, style: muted),
                ],
              ),
            ),
          },
        section('Measurements'),
        section('Phases'),
        for (final e in vector.phases.entries)
          _Row(
            key: Key('phase-${e.key}'),
            label: pack.phaseLabel(e.key),
            sub: '${_time(e.value.startFrame)} – ${_time(e.value.endFrame)}',
            confidence: e.value.confidence,
            numStyle: figures,
            subStyle: muted,
          ),
        section('Metrics'),
        for (final e in vector.metrics.entries)
          _Row(
            key: Key('metric-${e.key}'),
            label: pack.metricLabel(e.key),
            sub: pack.phaseLabel(e.value.phase),
            value: '${e.value.value.toStringAsFixed(1)} ${_units(e.key)}'
                .trim(),
            confidence: e.value.confidence,
            numStyle: figures,
            subStyle: muted,
          ),
        ExpansionTile(
          key: const Key('technical-details'),
          initiallyExpanded: false,
          title: const Text('Technical details'),
          children: [
            section('Body tracking'),
            _Row(
              label: 'Confidence',
              value: '${(vector.poseConfidenceSummary * 100).round()}%',
              confidence: vector.poseConfidenceSummary,
              numStyle: figures,
            ),
            section('Phase frames'),
            for (final e in vector.phases.entries)
              _Row(
                key: Key('phase-frames-${e.key}'),
                label: pack.phaseLabel(e.key),
                sub: 'frames ${e.value.startFrame}–${e.value.endFrame}',
                subStyle: muted,
              ),
            section('Specialist residuals'),
            for (final e in vector.specialistResiduals.entries)
              _Row(
                key: Key('residual-${e.key}'),
                label: e.key,
                value: e.value.toStringAsFixed(3),
                numStyle: figures,
              ),
          ],
        ),
      ],
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    super.key,
    required this.label,
    this.sub,
    this.value,
    this.confidence,
    this.numStyle,
    this.subStyle,
  });

  final String label;
  final String? sub;
  final String? value;
  final double? confidence;
  final TextStyle? numStyle;
  final TextStyle? subStyle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, overflow: TextOverflow.ellipsis),
                if (sub != null) Text(sub!, style: subStyle),
              ],
            ),
          ),
          if (value != null) ...[
            const SizedBox(width: 8),
            Text(value!, style: numStyle),
          ],
          if (confidence != null) ...[
            const SizedBox(width: 12),
            Tooltip(
              message: 'Confidence ${(confidence! * 100).round()}%',
              child: SizedBox(
                width: 40,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: confidence,
                    minHeight: 4,
                    backgroundColor: scheme.surfaceContainerHighest,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Overall score, warnings, and ranked deltas (expandable).
class _Comparison extends StatelessWidget {
  const _Comparison({
    required this.result,
    required this.pack,
    required this.profileLabel,
    this.focus,
    this.poseConfidenceSummary = 1.0,
  });

  final ComparisonResult result;
  final PackInfo pack;
  final String profileLabel;

  /// From deterministic pack-driven priority scoring.
  final String? focus;
  final double poseConfidenceSummary;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
      fontFeatures: _tabular,
    );
    final defs = {for (final m in pack.analysisPack.metrics) m.key: m};
    final isLowConfidence =
        result.isLowConfidenceScore || poseConfidenceSummary < lowConfidence;
    return Column(
      key: const Key('comparison'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                '${(result.overallScore * 100).round()}%',
                key: const Key('overall-score'),
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                  fontFeatures: _tabular,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        'style match with $profileLabel',
                        style: theme.textTheme.bodyMedium,
                      ),
                      if (isLowConfidence)
                        Container(
                          key: const Key('low-confidence-score-badge'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.secondaryContainer,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            'Low confidence · verify on video',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            '${result.metricsUsed} measurements compared'
            '${result.appliedPatches.isEmpty ? '' : ' · patches: ${result.appliedPatches.join(', ')}'}',
            key: const Key('comparison-coverage'),
            style: muted,
          ),
        ),
        if (focus != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Row(
              children: [
                Icon(
                  Icons.center_focus_strong,
                  size: 18,
                  color: scheme.primary,
                ),
                const SizedBox(width: 8),
                Text('Focus next: ', style: theme.textTheme.bodyMedium),
                Text(
                  focus!,
                  key: const Key('focus'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        for (final w in result.warnings)
          Container(
            key: Key('warning-${result.warnings.indexOf(w)}'),
            margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.errorContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  size: 16,
                  color: scheme.onErrorContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    w,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onErrorContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 2),
          child: Text(
            'BIGGEST DIFFERENCES',
            style: theme.textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
              letterSpacing: 0.8,
            ),
          ),
        ),
        for (final d in result.rankedDeltas)
          _DeltaTile(delta: d, def: defs[d.metricKey], pack: pack),
      ],
    );
  }
}

class _DeltaTile extends StatelessWidget {
  const _DeltaTile({
    required this.delta,
    required this.def,
    required this.pack,
  });

  final RankedDelta delta;
  final MetricDef? def;
  final PackInfo pack;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final d = delta;
    final unit = def?.unit ?? '';
    String v(double x) =>
        '${x.toStringAsFixed(1)}${unit == '°' ? '' : ' '}$unit';
    final (IconData icon, String dir) = switch (d.direction) {
      'higher' => (Icons.arrow_upward, 'Higher than coach'),
      'lower' => (Icons.arrow_downward, 'Lower than coach'),
      _ => (Icons.check, 'Within the coach\'s range'),
    };
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
      fontFeatures: _tabular,
    );
    final figures = theme.textTheme.bodyMedium?.copyWith(
      fontFeatures: _tabular,
      fontWeight: FontWeight.w600,
    );
    return ExpansionTile(
      key: Key('delta-${d.metricKey}'),
      tilePadding: const EdgeInsets.symmetric(horizontal: 16),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      leading: Icon(
        icon,
        size: 20,
        color: d.direction == 'neutral' ? scheme.primary : scheme.tertiary,
      ),
      title: Text(
        pack.metricLabel(d.metricKey),
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        '${pack.phaseLabel(d.phase)} · $dir · '
        '${d.distanceSpreads.toStringAsFixed(1)} spreads${d.confidence < 0.6 ? " · Uncertain" : ""}',
        style: muted,
      ),
      trailing: SizedBox(
        width: 40,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(
            value: ((d.rankingWeight ?? d.contribution) * 2).clamp(0.0, 1.0),
            minHeight: 4,
            color: scheme.tertiary,
            backgroundColor: scheme.surfaceContainerHighest,
          ),
        ),
      ),
      children: [
        if (def != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              describeMetric(def!, phaseLabel: pack.phaseLabel),
              key: Key('definition-${d.metricKey}'),
              style: theme.textTheme.bodySmall,
            ),
          ),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('This clip', style: muted),
                  Text(
                    v(d.userValue),
                    key: Key('user-${d.metricKey}'),
                    style: figures,
                  ),
                ],
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Coach', style: muted),
                  Text(
                    '${v(d.coachCenter)} ± ${v(d.coachSpread)}',
                    key: Key('coach-${d.metricKey}'),
                    style: figures,
                  ),
                ],
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Phase', style: muted),
                  Text(pack.phaseLabel(d.phase), style: figures),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}
