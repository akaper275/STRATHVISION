import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:analysis_engine/analysis_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../vision/athlete.dart';
import '../vision/person_detector.dart';
import '../vision/pose_service.dart';
import 'workspace_widgets.dart' show formatTime;

/// The result of the picker: a person to follow, or back to automatic.
sealed class AthleteChoice {
  const AthleteChoice();
}

class FollowPerson extends AthleteChoice {
  const FollowPerson(this.target);
  final AthleteTarget target;
}

class FollowAutomatic extends AthleteChoice {
  const FollowAutomatic();
}

/// Shows a frame of [clip] with the people found in it; the user taps the
/// athlete (and can turn a sideways picture upright). Returns null when
/// cancelled.
Future<AthleteChoice?> showAthletePicker(
  BuildContext context, {
  required ClipSource clip,
  required AthleteTrack found,
  bool asking = false,
  PeopleLoader? load,
}) =>
    showDialog<AthleteChoice>(
      context: context,
      builder: (_) => AthletePicker(
          clip: clip, found: found, asking: asking, load: load ?? PoseService.instance.peopleAt),
    );

class AthletePicker extends StatefulWidget {
  const AthletePicker({
    super.key,
    required this.clip,
    required this.found,
    required this.load,
    this.asking = false,
  });

  final ClipSource clip;
  final AthleteTrack found;
  final PeopleLoader load;

  /// Opened because the automatic pick was unsure.
  final bool asking;

  @override
  State<AthletePicker> createState() => _AthletePickerState();
}

class _AthletePickerState extends State<AthletePicker> {
  late int _turns = widget.found.target?.quarterTurns ?? 0;
  late int _frame = _initialFrame();
  PeopleFrame? _people;
  ui.Image? _image;
  bool _loading = true;
  bool _failed = false;
  int _loadSeq = 0;
  int? _focusedBoxIndex;
  final List<FocusNode> _boxFocusNodes = [];

  /// The selected point (0..1 of the shown view).
  (double, double)? _point;

  int get _maxFrame => widget.clip.frameCount > 0
      ? widget.clip.frameCount - 1
      : math.max(0, widget.found.candidatesFrame);

  int get _stepSize =>
      widget.clip.fps > 0 ? math.max(1, (widget.clip.fps / 2).round()) : 15;

  int _initialFrame() {
    final f = widget.found.candidatesFrame;
    if (f < 0) return 0;
    return widget.clip.frameCount > 0 ? f.clamp(0, _maxFrame) : f;
  }

  @override
  void initState() {
    super.initState();
    final t = widget.found.target;
    if (t != null && !widget.asking) _point = (t.x, t.y);
    _reload();
  }

  @override
  void dispose() {
    for (final node in _boxFocusNodes) {
      node.dispose();
    }
    _image?.dispose();
    super.dispose();
  }

  void _syncFocusNodes(int count) {
    while (_boxFocusNodes.length < count) {
      _boxFocusNodes.add(FocusNode(debugLabel: 'athlete-box-${_boxFocusNodes.length}'));
    }
    while (_boxFocusNodes.length > count) {
      _boxFocusNodes.removeLast().dispose();
    }
    if (_focusedBoxIndex != null && _focusedBoxIndex! >= count) {
      _focusedBoxIndex = null;
    }
  }

  Future<void> _reload() async {
    final seq = ++_loadSeq;
    setState(() {
      _loading = true;
      _failed = false;
    });
    PeopleFrame? people;
    ui.Image? image;
    var failed = false;
    try {
      people = await widget.load(widget.clip, _frame, _turns);
      if (!mounted || seq != _loadSeq) return;
      if (people != null) {
        final done = Completer<ui.Image>();
        ui.decodeImageFromPixels(
            people.rgba, people.width, people.height, ui.PixelFormat.rgba8888, done.complete);
        image = await done.future;
      } else {
        failed = true;
      }
    } catch (_) {
      failed = true;
    }
    if (!mounted || seq != _loadSeq) {
      image?.dispose();
      return;
    }
    _syncFocusNodes(failed ? 0 : (people?.people.length ?? 0));
    setState(() {
      _image?.dispose();
      _image = failed ? null : image;
      _people = failed ? null : people;
      _loading = false;
      _failed = failed;
    });
  }

  void _turn(int by) {
    _turns = (_turns + by) % 4;
    _point = null;
    _reload();
  }

  void _stepFrame(int delta) {
    if (_loading) return;
    final next = (_frame + delta).clamp(0, _maxFrame);
    if (next == _frame) return;
    _frame = next;
    _point = null;
    _reload();
  }

  void _selectBox(PersonBox b) {
    setState(() => _point = (b.cx, b.cy));
  }

  void _cycleBox(int delta) {
    final list = _people?.people;
    if (list == null || list.isEmpty || _loading) return;
    final current = selectedBoxIndex;
    final next = current == null
        ? (delta >= 0 ? 0 : list.length - 1)
        : (current + delta) % list.length;
    _selectBox(list[next]);
    if (next < _boxFocusNodes.length) {
      _boxFocusNodes[next].requestFocus();
    }
  }

  PersonBox? get _selectedBox {
    final p = _point, people = _people?.people;
    if (p == null || people == null) return null;
    PersonBox? best;
    for (final b in people) {
      if (b.contains(p.$1, p.$2) && (best == null || b.width * b.height < best.width * best.height)) {
        best = b;
      }
    }
    return best;
  }

  int? get selectedBoxIndex {
    final box = _selectedBox;
    final list = _people?.people;
    if (box == null || list == null) return null;
    for (var i = 0; i < list.length; i++) {
      if (identical(list[i], box)) return i;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final people = _people;
    final selected = _selectedBox;
    final confirmPoint = selected != null ? (selected.cx, selected.cy) : _point;
    final canStepPrev = !_loading && _frame > 0;
    final canStepNext = !_loading && _frame < _maxFrame;
    final frameTime = widget.clip.fps > 0
        ? formatTime(Duration(milliseconds: (_frame * 1000 / widget.clip.fps).round()))
        : null;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.bracketLeft): () => _stepFrame(-_stepSize),
        const SingleActivator(LogicalKeyboardKey.bracketRight): () => _stepFrame(_stepSize),
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _cycleBox(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _cycleBox(1),
      },
      child: Focus(
        autofocus: true,
        child: AlertDialog(
        key: const Key('athlete-picker'),
        title: Text(widget.asking ? 'Who is the athlete?' : 'Choose the athlete'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  widget.asking
                      ? 'More than one person is moving in this clip. Tap the person to measure, or tap anywhere on the image.'
                      : 'Tap the person to measure. If the picture is sideways or they enter later, turn or step frames.',
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 12),
                SizedBox(
                  height: math.max(
                    140.0,
                    math.min(360.0, MediaQuery.sizeOf(context).height * 0.4),
                  ),
                  child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _failed || _image == null || people == null
                        ? const Center(child: Text('This frame could not be shown.'))
                        : Center(
                            child: AspectRatio(
                              aspectRatio: people.width / people.height,
                              child: LayoutBuilder(
                                builder: (context, box) => Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    CustomPaint(
                                      foregroundPainter: _BoxesPainter(
                                        people.people,
                                        selected,
                                        _point,
                                        _focusedBoxIndex,
                                        theme.colorScheme.primary,
                                      ),
                                      child: RawImage(image: _image, fit: BoxFit.fill),
                                    ),
                                    for (var i = 0; i < people.people.length; i++)
                                      () {
                                        final b = people.people[i];
                                        return Positioned(
                                          left: b.x1 * box.maxWidth,
                                          top: b.y1 * box.maxHeight,
                                          width: math.max(1.0, b.width * box.maxWidth),
                                          height: math.max(1.0, b.height * box.maxHeight),
                                          child: Semantics(
                                            container: true,
                                            button: true,
                                            selected: identical(b, selected),
                                            label: 'Person ${i + 1} of ${people.people.length}',
                                            onTap: () => _selectBox(b),
                                            child: FocusableActionDetector(
                                              key: Key('athlete-box-$i'),
                                              focusNode: _boxFocusNodes[i],
                                              onShowFocusHighlight: (focused) {
                                                final next = focused
                                                    ? i
                                                    : (_focusedBoxIndex == i ? null : _focusedBoxIndex);
                                                if (_focusedBoxIndex != next) {
                                                  setState(() => _focusedBoxIndex = next);
                                                }
                                              },
                                              shortcuts: const {
                                                SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
                                                SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
                                              },
                                              actions: {
                                                ActivateIntent: CallbackAction<ActivateIntent>(
                                                  onInvoke: (_) {
                                                    _selectBox(b);
                                                    return null;
                                                  },
                                                ),
                                              },
                                              child: const SizedBox.expand(),
                                            ),
                                          ),
                                        );
                                      }(),
                                    GestureDetector(
                                      key: const Key('athlete-picker-image'),
                                      behavior: HitTestBehavior.translucent,
                                      onTapUp: (d) => setState(() => _point = (
                                            (d.localPosition.dx / box.maxWidth).clamp(0.0, 1.0),
                                            (d.localPosition.dy / box.maxHeight).clamp(0.0, 1.0),
                                          )),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  IconButton(
                    key: const Key('athlete-turn-left'),
                    tooltip: 'Turn left',
                    onPressed: _loading ? null : () => _turn(3),
                    icon: const Icon(Icons.rotate_left),
                  ),
                  IconButton(
                    key: const Key('athlete-turn-right'),
                    tooltip: 'Turn right',
                    onPressed: _loading ? null : () => _turn(1),
                    icon: const Icon(Icons.rotate_right),
                  ),
                  IconButton(
                    key: const Key('athlete-frame-prev'),
                    tooltip: 'Earlier frame ([)',
                    onPressed: canStepPrev ? () => _stepFrame(-_stepSize) : null,
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Text(
                    frameTime == null ? 'Frame $_frame' : 'Frame $_frame · $frameTime',
                    key: const Key('athlete-frame-label'),
                    style: theme.textTheme.bodySmall,
                  ),
                  IconButton(
                    key: const Key('athlete-frame-next'),
                    tooltip: 'Later frame (])',
                    onPressed: canStepNext ? () => _stepFrame(_stepSize) : null,
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                people == null || _loading
                    ? ''
                    : selected != null
                        ? 'Selected.'
                        : _point != null
                            ? 'Manual point selected.'
                            : people.people.isEmpty
                                ? 'Nobody found in this view.'
                                : '${people.people.length} ${people.people.length == 1 ? 'person' : 'people'} found. Tap one.',
                style: theme.textTheme.bodySmall,
              ),
              if (people != null && !_loading && people.people.isEmpty && _point == null)
                Text(
                  'Tap the image to select a point manually, or step frames.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            key: const Key('athlete-automatic'),
            onPressed: () => Navigator.of(context).pop(const FollowAutomatic()),
            child: const Text('Pick automatically'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('athlete-confirm'),
            onPressed: confirmPoint == null || _loading
                ? null
                : () => Navigator.of(context).pop(
                      FollowPerson(
                        AthleteTarget(
                          quarterTurns: _turns,
                          frame: _frame,
                          x: confirmPoint.$1,
                          y: confirmPoint.$2,
                        ),
                      ),
                    ),
            child: const Text('Measure this person'),
          ),
        ],
        ),
      ),
    );
  }
}

class _BoxesPainter extends CustomPainter {
  _BoxesPainter(this.people, this.selected, this.point, this.focusedIndex, this.color);
  final List<PersonBox> people;
  final PersonBox? selected;
  final (double, double)? point;
  final int? focusedIndex;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    for (var i = 0; i < people.length; i++) {
      final b = people[i];
      final on = identical(b, selected);
      final focused = focusedIndex == i;
      final r = Rect.fromLTRB(b.x1 * size.width, b.y1 * size.height, b.x2 * size.width, b.y2 * size.height);
      canvas.drawRect(
          r,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = on ? 4 : 2
            ..color = on ? color : Colors.white.withValues(alpha: 0.85));
      if (focused) {
        canvas.drawRect(
            r.inflate(3),
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 2
              ..color = color.withValues(alpha: 0.85));
      } else if (!on) {
        canvas.drawRect(
            r.deflate(2),
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1
              ..color = Colors.black.withValues(alpha: 0.5));
      }
    }
    if (point != null && selected == null) {
      final center = Offset(point!.$1 * size.width, point!.$2 * size.height);
      final ring = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..color = color;
      final outline = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4.5
        ..color = Colors.black.withValues(alpha: 0.65);
      canvas.drawCircle(center, 10, outline);
      canvas.drawCircle(center, 10, ring);
      canvas.drawLine(center + const Offset(-14, 0), center + const Offset(14, 0), outline);
      canvas.drawLine(center + const Offset(0, -14), center + const Offset(0, 14), outline);
      canvas.drawLine(center + const Offset(-14, 0), center + const Offset(14, 0), ring);
      canvas.drawLine(center + const Offset(0, -14), center + const Offset(0, 14), ring);
    }
  }

  @override
  bool shouldRepaint(_BoxesPainter old) =>
      old.people != people ||
      old.selected != selected ||
      old.point != point ||
      old.focusedIndex != focusedIndex;
}
