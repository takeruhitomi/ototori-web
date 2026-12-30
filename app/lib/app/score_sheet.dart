import 'dart:math' as math;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../image_size.dart';
import '../omr_symbols.dart';
import '../score.dart';
import 'bar_model.dart';
import 'direct_editor_overlay.dart';
import 'practice_session.dart';
import 'theme.dart';
import 'touch_guard.dart';

/// Normalized bar rectangle on a page (0..1 in both axes).
class BarBox {
  const BarBox(this.measure, this.rect, this.system, [this.anchors = const []]);
  final int measure;
  final Rect rect;
  /// The whole system (staff group) the bar belongs to.
  final Rect system;
  /// (fraction of the bar, normalized x) at recognized note positions, in
  /// order; empty when the bar has no positions.
  final List<Offset> anchors;

  /// x (0..1 of the page) of the playhead at [fraction] through the bar.
  double xAt(double fraction) {
    final f = fraction.clamp(0.0, 1.0);
    if (anchors.length < 2) return rect.left + rect.width * f;
    for (var i = 1; i < anchors.length; i++) {
      final a = anchors[i - 1], b = anchors[i];
      if (f <= b.dx || i == anchors.length - 1) {
        final t = b.dx == a.dx ? 0.0 : ((f - a.dx) / (b.dx - a.dx)).clamp(0.0, 1.0);
        return a.dy + (b.dy - a.dy) * t;
      }
    }
    return rect.right;
  }
}

/// Bar boxes per page from the recognition layout. Bars with recognized
/// barlines ([staves]' `bounds`) use them; the others divide their system
/// evenly, as in the browser version.
Map<int, List<BarBox>> barBoxes(Map? layout, List<Map> measures, {List<List>? staves}) {
  final result = <int, List<BarBox>>{};
  for (final page in (layout?['pages'] as List? ?? const [])) {
    if (page is! Map) continue;
    final number = page['page'] as int? ?? 1;
    final width = (page['width'] as num?)?.toDouble() ?? 1, height = (page['height'] as num?)?.toDouble() ?? 1;
    final boxes = <BarBox>[];
    for (final region in (page['systems'] as List? ?? const []).cast<Map>()) {
      final bars = [for (var i = 0; i < measures.length; i++)
        if ((measures[i]['page'] ?? 1) == number &&
          (measures[i]['system'] == region['index'] ||
            (region['first_measure'] is num && i + 1 >= region['first_measure'] && i + 1 <= region['last_measure']))) i];
      if (bars.isEmpty) continue;
      final x0 = (region['x0'] as num) / width, x1 = (region['x1'] as num) / width;
      final y0 = (region['y0'] as num) / height, y1 = (region['y1'] as num) / height;
      final system = Rect.fromLTRB(x0, y0, x1, y1);
      final w = (x1 - x0) / bars.length;
      for (var k = 0; k < bars.length; k++) {
        var left = x0 + k * w, right = x0 + (k + 1) * w;
        final points = <double, List<double>>{};
        double? b0, b1;
        for (final staff in staves ?? const []) {
          if (bars[k] >= staff.length) continue;
          final bar = staff[bars[k]];
          if (bar is! Map) continue;
          final bounds = bar['bounds'];
          if (bounds is Map) {
            if (bounds['x0'] is num && (b0 == null || bounds['snapped0'] == true)) b0 = (bounds['x0'] as num) / width;
            if (bounds['x1'] is num && (b1 == null || bounds['snapped1'] == true)) b1 = (bounds['x1'] as num) / width;
          }
          final time = bar['time_sig'];
          final length = time is List && time.length == 2 && time[0] is num && time[1] is num && time[1] != 0
            ? (time[0] as num) * 4 / (time[1] as num) : 4.0;
          for (final e in (bar['events'] as List? ?? const [])) {
            final place = e is Map ? e['place'] : null;
            if (place is! Map || place['x'] is! num || e['grace'] == true) continue;
            final onset = _beat(e['onset']);
            if (onset == null || length <= 0) continue;
            points.putIfAbsent(onset / length, () => []).add((place['x'] as num) / width);
          }
        }
        if (b0 != null) left = b0;
        if (b1 != null) right = b1;
        if (right <= left) { left = x0 + k * w; right = x0 + (k + 1) * w; }
        // Median x per beat, kept moving forward.
        final anchors = <Offset>[];
        for (final f in points.keys.toList()..sort()) {
          final xs = points[f]!..sort();
          final x = xs[xs.length ~/ 2];
          if (x <= left || x >= right || (anchors.isNotEmpty && x <= anchors.last.dy)) continue;
          anchors.add(Offset(f, x));
        }
        if (anchors.isNotEmpty) {
          if (anchors.first.dx > 0) anchors.insert(0, Offset(0, left));
          anchors.add(Offset(1, right));
        }
        boxes.add(BarBox(bars[k], Rect.fromLTRB(left, y0, right, y1), system, anchors));
      }
    }
    result[number] = boxes;
  }
  return result;
}

double? _beat(Object? v) {
  if (v is num) return v.toDouble();
  final parts = '$v'.split('/');
  final a = double.tryParse(parts[0]), b = parts.length == 2 ? double.tryParse(parts[1]) : 1.0;
  return a == null || b == null || b == 0 ? null : a / b;
}

/// The original score as a continuous, zoomable column of pages.
///
/// The current bar is highlighted with a moving playhead, the view follows
/// playback, and tapping a bar moves playback there. In [editMode] the view
/// zooms to [editMeasure] and its notes are edited on the page.
class ScoreSheet extends StatefulWidget {
  const ScoreSheet({super.key, required this.session, this.onEditBar, this.showNotes = true,
    this.editMode = false, this.editMeasure, this.editSelection, this.includePiano = false, this.dimOriginalInEdit = true,
    this.overlayOpacity = 1.0, this.peeking = false,
    this.popover, this.onSelectEditMeasure, this.onSelectNote, this.onClearSelection, this.onDropPitch, this.onDropDuration,
    this.onAddNoteAt, this.onPreviewPitch});
  final PracticeSession session;
  /// Draw the recognized note heads over the original.
  final bool showNotes;
  /// Long press on a bar: open it for editing.
  final ValueChanged<int>? onEditBar;
  final bool editMode;
  final int? editMeasure;
  final Selection? editSelection;
  /// Edit the piano staves too.
  final bool includePiano;
  /// The tools of the chosen note, floated beside it.
  final Widget? popover;
  final bool dimOriginalInEdit;
  final double overlayOpacity;
  /// The original is being looked at: everything over it gives way for now.
  final bool peeking;
  double get effectiveOpacity => peeking ? 0.0 : overlayOpacity.clamp(0.0, 1.0);
  /// A tap on another bar while editing.
  final ValueChanged<int>? onSelectEditMeasure;
  final void Function(int staff, int event, int pitch)? onSelectNote;
  /// A tap on empty paper of the edited bar.
  final VoidCallback? onClearSelection;
  final void Function(Selection sel, int step)? onDropPitch;
  final void Function(Selection sel, BeatFraction duration)? onDropDuration;
  /// A long press on a staff. [pagePos] is where the new note head goes (page pixels).
  final void Function(int staff, BeatFraction beat, int step, Offset pagePos)? onAddNoteAt;
  final void Function(int sounding, bool piano)? onPreviewPitch;
  @override
  State<ScoreSheet> createState() => _ScoreSheetState();
}

class _ScoreSheetState extends State<ScoreSheet> with SingleTickerProviderStateMixin {
  static const _channel = MethodChannel('jp.choiromr.mobile/pdf');
  static const _gap = 12.0;
  final _transform = TransformationController();
  /// Taps, long presses and drags wait until a pinch is well over.
  final _touch = TouchGuard();
  late final AnimationController _scroll = AnimationController(vsync: this, duration: const Duration(milliseconds: 420));
  Animation<Matrix4>? _scrollAnimation;
  final _images = <int, Uint8List>{};
  final _aspects = <int, double>{};
  final _loading = <int>{};
  final _errors = <int, String>{};
  String? _hash;
  Size _viewport = Size.zero;
  int _visiblePage = 1;
  bool _detached = false;
  int _followed = -1;
  Map<int, List<BarBox>> _boxes = const {};
  Map? _boxesLayout;
  int _boxesCount = -1;
  int _boxesRevision = -1;
  final _marksByPage = <int, List<NoteMark>>{};
  ScoreDocument? _marksScore;
  Map? _marksLayout;
  int _marksRevision = -1;
  EditScene? _scene;
  Object? _sceneKey;
  /// The zoom to the edited bar (or back) waits for the next layout.
  bool _zoomPending = false, _unzoomPending = false;
  int _zoomedCount = -1;
  /// A note is being dragged, or the page panned or pinched: the tools hide.
  bool _dragging = false, _interacting = false;
  static const _pianoHint = 'ピアノ伴奏の細かい編集は PC の MuseScore（MusicXML 書き出し→戻す）がおすすめです。右上メニューから一時的に有効にもできます。';

  /// The edited bar's geometry, rebuilt only when it changes.
  EditScene? get scene {
    final score = session.score;
    final m = widget.editMeasure;
    if (!widget.editMode || score == null || m == null) return null;
    final key = (identityHashCode(score), score.revision, m, identityHashCode(session.layout), widget.includePiano);
    if (key != _sceneKey) { _sceneKey = key; _scene = EditScene.of(score, session.layout, m, includePiano: widget.includePiano); }
    return _scene;
  }

  /// Recognized heads of one page, computed when the page comes near the view
  /// and kept until the score changes.
  List<NoteMark> _marksFor(int page) {
    final score = session.score;
    if (score == null) return const [];
    if (!identical(score, _marksScore) || score.revision != _marksRevision || !identical(session.layout, _marksLayout)) {
      _marksByPage.clear();
      _marksScore = score; _marksRevision = score.revision; _marksLayout = session.layout;
    }
    if ((page - _visiblePage).abs() > 2) return const [];
    return _marksByPage[page] ??= noteMarksForPage(score, session.layout, page);
  }

  PracticeSession get session => widget.session;
  int get _pages => math.max(session.sourcePages, 1);

  @override
  void initState() {
    super.initState();
    _hash = session.sourceHash;
    session.addListener(_sessionChanged);
    _transform.addListener(_transformChanged);
    _scroll.addListener(() { if (_scrollAnimation != null) _transform.value = _scrollAnimation!.value; });
    _zoomPending = widget.editMode;
    _zoomedCount = session.measureCount;
  }

  @override
  void didUpdateWidget(covariant ScoreSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != session) {
      oldWidget.session.removeListener(_sessionChanged);
      session.addListener(_sessionChanged);
    }
    final count = session.measureCount;
    if (widget.editMode) {
      // Also after bars were split or joined: the edited bar moved.
      if (!oldWidget.editMode || oldWidget.editMeasure != widget.editMeasure || count != _zoomedCount ||
          oldWidget.includePiano != widget.includePiano) {
        _zoomPending = true; _dragging = false;
      }
    } else if (oldWidget.editMode) {
      _zoomPending = false; _unzoomPending = true; _dragging = false; _interacting = false;
    }
    _zoomedCount = count;
  }

  @override
  void dispose() {
    session.removeListener(_sessionChanged);
    _transform.dispose();
    _touch.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _resetForScore() {
    _hash = session.sourceHash;
    _images.clear(); _aspects.clear(); _loading.clear(); _errors.clear();
    _transform.value = Matrix4.identity();
    _detached = false; _followed = -1; _visiblePage = 1;
  }

  Map<int, List<BarBox>> get boxes {
    final layout = session.layout;
    final count = session.measureCount;
    final revision = session.score?.revision ?? -1;
    if (!identical(layout, _boxesLayout) || count != _boxesCount || revision != _boxesRevision) {
      _boxes = barBoxes(layout, session.measures, staves: [for (final st in session.score?.staves ?? const []) st['measures'] as List]);
      _boxesLayout = layout; _boxesCount = count; _boxesRevision = revision;
    }
    return _boxes;
  }

  double _aspect(int page) {
    if (_aspects[page] != null) return _aspects[page]!;
    for (final p in (session.layout?['pages'] as List? ?? const [])) {
      if (p is Map && p['page'] == page && p['width'] is num && p['height'] is num) {
        return (p['width'] as num) / (p['height'] as num);
      }
    }
    return 1 / 1.414;
  }

  double _pageHeight(int page) => _viewport.width / _aspect(page);
  double _pageTop(int page) {
    var y = _gap;
    for (var p = 1; p < page; p++) { y += _pageHeight(p) + _gap; }
    return y;
  }
  double get _contentHeight => _pageTop(_pages + 1);

  void _sessionChanged() {
    if (!mounted) return;
    if (session.sourceHash != _hash) {
      setState(_resetForScore);
      // The view may not move, so nothing else would ask for the new pages.
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _ensureLoaded(); });
    }
    if (!widget.editMode) _follow();
  }

  void _transformChanged() {
    if (_viewport.isEmpty) return;
    final scale = _transform.value.getMaxScaleOnAxis();
    final top = -_transform.value.getTranslation().y / scale;
    final middle = top + _viewport.height / scale / 3;
    var page = 1;
    for (var p = 1; p <= _pages; p++) { if (_pageTop(p) <= middle) page = p; }
    if (page != _visiblePage) setState(() => _visiblePage = page);
    _ensureLoaded();
  }

  void _ensureLoaded() {
    final hash = _hash;
    if (hash == null) return;
    // Keep a window of pages for scrolling back and forth.
    _images.removeWhere((p, _) => (p - _visiblePage).abs() > 4);
    void load(int p) {
      if (p < 1 || p > _pages || _images.containsKey(p) || _loading.contains(p) || _errors.containsKey(p)) return;
      _load(hash, p);
    }
    // The page on screen first, on its own; its neighbors once it is there.
    load(_visiblePage);
    if (!_images.containsKey(_visiblePage) && !_errors.containsKey(_visiblePage)) return;
    load(_visiblePage + 1);
    load(_visiblePage - 1);
  }

  Future<void> _load(String hash, int page) async {
    _loading.add(page);
    try {
      final image = await _channel.invokeMethod<Uint8List>('renderSourcePage', {'hash': hash, 'page': page - 1});
      if (image == null || image.isEmpty) throw const FormatException('原譜画像がありません。');
      final ratio = imageAspectRatio(image) ?? _aspect(page);
      if (!mounted || hash != _hash) return;
      setState(() { _images[page] = image; _aspects[page] = ratio; });
    } on PlatformException catch (e) {
      if (mounted && hash == _hash) setState(() => _errors[page] = e.message ?? '原譜を表示できませんでした。');
    } on FormatException catch (e) {
      if (mounted && hash == _hash) setState(() => _errors[page] = e.message);
    } catch (_) {
      if (mounted && hash == _hash) setState(() => _errors[page] = '原譜を表示できませんでした。');
    } finally {
      // After a switch of score, _loading belongs to the new one.
      if (hash == _hash) {
        _loading.remove(page);
        if (mounted && page == _visiblePage) _ensureLoaded();
      }
    }
  }

  /// Scrolls so the system holding the current bar is in view.
  void _follow({bool force = false}) {
    if (_viewport.isEmpty || session.score == null) return;
    final measure = session.currentMeasure;
    if (!force && (!session.follow || _detached || measure == _followed)) return;
    _followed = measure;
    final page = (session.measures.length > measure ? session.measures[measure]['page'] as int? : null) ?? 1;
    final box = boxes[page]?.where((b) => b.measure == measure).firstOrNull;
    final scale = _transform.value.getMaxScaleOnAxis();
    final pageTop = _pageTop(page), pageH = _pageHeight(page);
    final top = box == null ? pageTop : pageTop + box.system.top * pageH;
    final bottom = box == null ? pageTop + math.min(pageH, _viewport.height / scale) : pageTop + box.system.bottom * pageH;
    final visibleTop = -_transform.value.getTranslation().y / scale;
    final visibleBottom = visibleTop + _viewport.height / scale;
    if (!force && top >= visibleTop + 8 && bottom <= visibleBottom - 8) return;
    final maxScroll = math.max(0.0, _contentHeight * scale - _viewport.height);
    final targetY = -(top * scale - _viewport.height * 0.18).clamp(0.0, maxScroll);
    final start = _transform.value.clone();
    final end = start.clone()..setTranslationRaw(start.getTranslation().x, targetY, 0);
    _scrollAnimation = Matrix4Tween(begin: start, end: end).animate(CurvedAnimation(parent: _scroll, curve: Curves.easeInOutCubic));
    if (MediaQuery.of(context).disableAnimations) { _transform.value = end; } else { _scroll.forward(from: 0); }
  }

  void _animateTo(Matrix4 end) {
    _scroll.stop();
    _scrollAnimation = Matrix4Tween(begin: _transform.value.clone(), end: end)
      .animate(CurvedAnimation(parent: _scroll, curve: Curves.easeInOutCubic));
    if (MediaQuery.of(context).disableAnimations) { _transform.value = end; } else { _scroll.forward(from: 0); }
  }

  /// The edited staves of the bar, as large as the width allows.
  void _zoomToBar() {
    final scene = this.scene;
    if (scene == null || _viewport.isEmpty) return;
    final page = scene.view.page;
    final width = _viewport.width - 16, height = _pageHeight(page);
    final unit = width / scene.view.pageWidth;
    // The clef and key before the first note need no room of their own.
    var from = scene.x0 + (scene.x1 - scene.x0) * 0.3;
    for (final st in scene.staves) {
      for (final event in st.events) { from = math.min(from, event.x - 5 * st.lines.half(event.x)); }
    }
    final left = 8 + math.max(from, scene.x0) * unit, right = 8 + scene.x1 * unit;
    final top = _pageTop(page) + scene.top / scene.view.pageHeight * height;
    final bottom = _pageTop(page) + scene.bottom / scene.view.pageHeight * height;
    // On wide screens filling the width would blow a staff space past what helps.
    final space = 2 * scene.staves.first.lines.half(scene.x0) * unit;
    // A strip of each neighbor stays in view, to tap over to it. All the staves
    // show at once unless that would make a staff space too small to touch.
    final scale = math.min(math.min(_viewport.width * 0.88 / (right - left), 28 / space),
      math.max(_viewport.height / (bottom - top), 16 / space)).clamp(1.2, 5.0);
    var x = _viewport.width / 2 - (left + right) / 2 * scale;
    var y = _viewport.height / 2 - (top + bottom) / 2 * scale;
    // Staves taller than the view start at the top, or at the chosen one.
    if ((bottom - top) * scale > _viewport.height) {
      y = 8 - top * scale;
      final anchor = scene.anchorOf(widget.editSelection);
      if (anchor != null) {
        final at = _pageTop(page) + anchor.dy / scene.view.pageHeight * height;
        y = _viewport.height / 2 - at * scale;
      }
    }
    x = x.clamp(math.min(0.0, _viewport.width - _viewport.width * scale), 0.0);
    y = y.clamp(math.min(0.0, _viewport.height - _contentHeight * scale), 0.0);
    _animateTo(Matrix4.diagonal3Values(scale, scale, 1)..setTranslationRaw(x, y, 0));
  }

  void _unzoom() {
    _scroll.stop();
    _transform.value = Matrix4.identity();
    _detached = false;
    _follow(force: true);
  }

  /// Page pixels under [local] of the edited page, and per screen pixel.
  (Offset, double) _pagePoint(EditScene scene, Offset local, Size size) {
    final k = size.width / scene.view.pageWidth;
    return (Offset(local.dx / k, local.dy / size.height * scene.view.pageHeight),
      1 / (k * _transform.value.getMaxScaleOnAxis()));
  }

  /// A tap while editing: a note of the edited bar, empty paper, or another bar.
  void _onEditTap(int page, Offset local, Size size) {
    final scene = this.scene;
    final score = session.score;
    final hit = _hit(page, local, size);
    if (scene != null && score != null && page == scene.view.page) {
      final (p, px) = _pagePoint(scene, local, size);
      final inside = scene.contains(p);
      final note = inside ? scene.noteAt(p, 22 * px) : null;
      if (note != null) {
        HapticFeedback.selectionClick();
        widget.onSelectNote?.call(note.staff, note.event, note.pitch);
        final event = scene.eventOf(note);
        if (event != null && !event.rest) {
          widget.onPreviewPitch?.call(event.pitches[note.pitch], isPianoStaff(score, note.staff));
        }
        return;
      }
      if (scene.onHiddenPiano(p)) { session.notice(_pianoHint); return; }
      if (inside || hit?.measure == widget.editMeasure) { widget.onClearSelection?.call(); return; }
    }
    if (hit != null && hit.measure != widget.editMeasure) {
      HapticFeedback.selectionClick();
      widget.onSelectEditMeasure?.call(hit.measure);
    }
  }

  /// A long press on a staff of the edited bar adds a note there.
  void _onEditLongPress(int page, Offset local, Size size) {
    final scene = this.scene;
    if (scene == null || session.score == null || page != scene.view.page) return;
    final (p, px) = _pagePoint(scene, local, size);
    if (scene.onHiddenPiano(p)) { session.notice(_pianoHint); return; }
    if (!scene.contains(p) || p.dx < scene.x0 || p.dx > scene.x1) return;
    final target = scene.addTarget(p);
    if (target == null) return;
    final st = scene.staffOf(target.staff)!;
    if ((p.dy - st.middle(p.dx)).abs() > 12 * st.lines.half(p.dx)) return;
    final note = scene.noteAt(p, 22 * px);
    final existing = scene.eventOf(note);
    // A press on a printed note of that very line chooses it.
    if (note != null && note.staff == target.staff && existing != null && !existing.rest &&
        existing.heads.any((h) => h.pitch == note.pitch && st.lines.stepAt(h.y, h.x, st.bar.bottomStep) == target.step &&
          (h.x - p.dx).abs() < 3 * st.lines.half(h.x))) {
      widget.onSelectNote?.call(note.staff, note.event, note.pitch);
      return;
    }
    HapticFeedback.mediumImpact();
    widget.onAddNoteAt?.call(target.staff, target.beat, target.step, target.head);
  }

  /// While editing, only empty staff space of the bar: a finger resting on a
  /// head may still start to drag it, and a slow tap elsewhere stays a tap.
  bool _canLongPress(int page, Offset local, Size size) {
    if (!widget.editMode) return true;
    final scene = this.scene;
    if (scene == null || page != scene.view.page) return false;
    final (p, px) = _pagePoint(scene, local, size);
    return scene.contains(p) && !scene.onHead(p, px);
  }

  BarBox? _hit(int page, Offset local, Size size) {
    final point = Offset(local.dx / size.width, local.dy / size.height);
    final candidates = boxes[page] ?? const [];
    for (final b in candidates) {
      if (point.dy >= b.system.top && point.dy <= b.system.bottom && point.dx >= b.rect.left && point.dx < b.rect.right) return b;
    }
    // Taps just outside a system (lyrics, margins) pick the nearest system's bar.
    if (candidates.isNotEmpty) {
      double distance(BarBox b) => (point.dy - b.system.center.dy).abs() + (point.dx < b.rect.left ? b.rect.left - point.dx : point.dx > b.rect.right ? point.dx - b.rect.right : 0);
      final nearest = candidates.reduce((a, b) => distance(a) <= distance(b) ? a : b);
      if ((point.dy - nearest.system.center.dy).abs() < nearest.system.height) return nearest;
    }
    return null;
  }

  void _onLongPress(int page, Offset local, Size size) {
    if (_touch.multiTouch) return;
    if (widget.editMode) return _onEditLongPress(page, local, size);
    final hit = _hit(page, local, size);
    if (hit == null || widget.onEditBar == null) return;
    HapticFeedback.mediumImpact();
    widget.onEditBar!(hit.measure);
  }

  void _onTap(int page, Offset local, Size size) {
    if (_touch.multiTouch) return;
    if (widget.editMode) return _onEditTap(page, local, size);
    final hit = _hit(page, local, size);
    if (hit == null) {
      if ((boxes[page] ?? const []).isEmpty) session.notice('このページには段の位置情報がありません。下の再生バーで移動してください。');
      return;
    }
    HapticFeedback.selectionClick();
    setState(() { _detached = false; _followed = hit.measure; });
    session.seekToMeasure(hit.measure);
  }

  /// The chosen note on screen, or null when there is none in view.
  Offset? _selectedInView(EditScene scene) {
    final anchor = scene.anchorOf(widget.editSelection);
    if (anchor == null) return null;
    final page = scene.view.page;
    final at = MatrixUtils.transformPoint(_transform.value, Offset(
      8 + anchor.dx / scene.view.pageWidth * (_viewport.width - 16),
      _pageTop(page) + anchor.dy / scene.view.pageHeight * _pageHeight(page)));
    return (Offset.zero & _viewport).contains(at) ? at : null;
  }

  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    return LayoutBuilder(builder: (context, constraints) {
      final size = Size(constraints.maxWidth, constraints.maxHeight);
      final editing = widget.editMode;
      if (size != _viewport) {
        _viewport = size;
        if (editing) _zoomPending = true;
        WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) { _ensureLoaded(); if (!widget.editMode) _follow(force: true); } });
      }
      if (_zoomPending || _unzoomPending) {
        final zoom = _zoomPending;
        _zoomPending = false; _unzoomPending = false;
        WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) { zoom ? _zoomToBar() : _unzoom(); } });
      }
      final scene = this.scene;
      final current = session.currentMeasure;
      final loopBars = session.loop && session.plan != null
        ? {for (var i = session.loopFrom; i <= session.loopTo && i < session.plan!.order.length; i++) session.plan!.order[i]}
        : const <int>{};
      final opacity = widget.effectiveOpacity;
      return Stack(children: [
        Positioned.fill(child: InteractiveViewer(
          transformationController: _transform,
          constrained: false,
          minScale: 1, maxScale: 6,
          boundaryMargin: EdgeInsets.zero,
          onInteractionStart: (_) {
            _scroll.stop();
            if (editing) setState(() => _interacting = true);
            if (!editing && session.playing && session.follow) setState(() => _detached = true);
          },
          onInteractionEnd: (_) { if (_interacting) setState(() => _interacting = false); },
          child: SizedBox(width: size.width, height: _contentHeight, child: Column(children: [
            for (var p = 1; p <= _pages; p++) ...[
              const SizedBox(height: _gap),
              SizedBox(width: size.width, height: _pageHeight(p), child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: _Page(
                  image: _images[p], error: _errors[p], cacheWidth: (size.width * MediaQuery.devicePixelRatioOf(context)).round(),
                  boxes: boxes[p] ?? const [], current: current,
                  marks: widget.showNotes && !editing ? _marksFor(p) : const [], fraction: session.barFraction,
                  showPlayhead: session.prepared, loopBars: loopBars, editing: editing, opacity: opacity,
                  overlay: scene == null || scene.view.page != p ? null : DirectEditOverlay(score: session.score!, scene: scene,
                    selection: widget.editSelection, transform: _transform, touch: _touch, dim: widget.dimOriginalInEdit,
                    overlayOpacity: opacity,
                    playhead: session.prepared && current == widget.editMeasure ? session.barFraction : null,
                    onSelectNote: widget.onSelectNote, onDropPitch: widget.onDropPitch, onDropDuration: widget.onDropDuration,
                    onPreviewPitch: widget.onPreviewPitch,
                    onDraggingChanged: (dragging) { if (mounted) setState(() => _dragging = dragging); }),
                  onRetry: () => setState(() { _errors.remove(p); _ensureLoaded(); }),
                  touch: _touch,
                  onTap: (local, s) => _onTap(p, local, s),
                  onLongPress: (local, s) => _onLongPress(p, local, s),
                  canLongPress: (local, s) => _canLongPress(p, local, s)),
              )),
            ],
          ])),
        )),
        Positioned(top: 10, right: 12, child: IgnorePointer(child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(color: c.surfaceRaised.withValues(alpha: 0.92), borderRadius: BorderRadius.circular(20),
            border: Border.all(color: c.separator)),
          child: Text('$_visiblePage / $_pages', style: Theme.of(context).textTheme.labelMedium),
        ))),
        if (!editing && _detached && session.follow) Positioned(bottom: 12, left: 0, right: 0, child: Center(child: FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size(44, 40), shape: const StadiumBorder()),
          onPressed: () { setState(() => _detached = false); _follow(force: true); },
          icon: const Icon(Icons.my_location_rounded, size: 18), label: const Text('再生位置に戻る')))),
        if (editing && widget.popover != null && opacity >= 0.05 && scene != null && !_dragging && !_interacting)
          Positioned.fill(child: AnimatedBuilder(animation: _transform, child: widget.popover, builder: (context, child) {
            final at = _selectedInView(scene);
            return at == null ? const SizedBox.shrink()
              : CustomSingleChildLayout(delegate: _PopoverPlacement(at), child: child);
          })),
      ]);
    });
  }
}

/// Above the note, or below it near the top edge; always inside the view.
class _PopoverPlacement extends SingleChildLayoutDelegate {
  _PopoverPlacement(this.note);
  final Offset note;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    var top = note.dy - childSize.height - 28;
    if (top < 8) top = math.min(note.dy + 42, math.max(8.0, size.height - childSize.height - 8));
    return Offset((note.dx - childSize.width / 2).clamp(8.0, math.max(8.0, size.width - childSize.width - 8)), top);
  }

  @override
  bool shouldRelayout(_PopoverPlacement old) => old.note != note;
}

/// A long press that leaves alone the points [allowed] turns down.
class _SelectiveLongPress extends LongPressGestureRecognizer with SingleFinger {
  _SelectiveLongPress(this.touch) { touch.addListener(yieldToPinch); }
  @override
  final TouchGuard touch;
  bool Function(Offset local)? allowed;

  @override
  bool isPointerAllowed(PointerEvent event) =>
    (allowed?.call(event.localPosition) ?? true) && super.isPointerAllowed(event);
}

class _Page extends StatelessWidget {
  const _Page({required this.image, required this.error, required this.cacheWidth, required this.boxes, required this.marks,
    required this.current, required this.fraction, required this.showPlayhead, required this.loopBars,
    required this.onRetry, required this.touch, required this.onTap, required this.onLongPress, required this.canLongPress,
    this.editing = false, this.opacity = 1.0, this.overlay});
  final Uint8List? image;
  final String? error;
  final int cacheWidth;
  final List<BarBox> boxes;
  final List<NoteMark> marks;
  final int current;
  final double fraction;
  final bool showPlayhead;
  final Set<int> loopBars;
  final VoidCallback onRetry;
  final TouchGuard touch;
  final void Function(Offset local, Size size) onTap;
  final void Function(Offset local, Size size) onLongPress;
  final bool Function(Offset local, Size size) canLongPress;
  /// The bar highlight and playhead give way to the editor's own drawing.
  final bool editing;
  /// Strength of the recognized heads; the sounding ones stay clear.
  final double opacity;
  final Widget? overlay;

  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    return LayoutBuilder(builder: (context, box) => RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {
        TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(TapGestureRecognizer.new,
          (r) => r.onTapUp = (d) => onTap(d.localPosition, box.biggest)),
        _SelectiveLongPress: GestureRecognizerFactoryWithHandlers<_SelectiveLongPress>(() => _SelectiveLongPress(touch),
          (r) => r
            ..allowed = ((local) => canLongPress(local, box.biggest))
            ..onLongPressStart = (d) => onLongPress(d.localPosition, box.biggest)),
      },
      child: DecoratedBox(
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(4),
          boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.08), blurRadius: 6, offset: const Offset(0, 1))]),
        child: Stack(fit: StackFit.expand, children: [
          if (image != null) ClipRRect(borderRadius: BorderRadius.circular(4), child: Image.memory(image!,
            fit: BoxFit.fill, gaplessPlayback: true, cacheWidth: cacheWidth,
            errorBuilder: (context, e, s) => const Center(child: Text('原譜画像を開けませんでした。'))))
          else if (error != null) Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(error!, textAlign: TextAlign.center, style: const TextStyle(color: Color(0xFF5B6283))),
            TextButton(onPressed: onRetry, child: const Text('再読み込み')),
          ]))
          else const Center(child: SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 2.5))),
          // The original a little lighter, so the drawn notes read against it.
          if (image != null && marks.isNotEmpty && opacity > 0.001) ...[
            IgnorePointer(child: ColoredBox(color: Colors.white.withValues(alpha: 0.35 * opacity))),
            IgnorePointer(child: Opacity(opacity: opacity, child: RepaintBoundary(child: CustomPaint(painter: _NotePainter(marks))))),
          ],
          if (!editing) IgnorePointer(child: CustomPaint(painter: _BarPainter(boxes: boxes, current: current, fraction: fraction,
            showPlayhead: showPlayhead, loopBars: loopBars, attention: c.attention,
            markFill: c.markFill, markLine: c.markLine, playhead: c.playhead))),
          // Above the bar highlight: what sounds now.
          if (image != null && marks.isNotEmpty) IgnorePointer(child: CustomPaint(
            painter: _ActivePainter(marks: marks, measure: current, fraction: fraction, color: c.playhead))),
          if (overlay != null) overlay!,
        ]),
      ),
    ));
  }
}

class _BarPainter extends CustomPainter {
  _BarPainter({required this.boxes, required this.current, required this.fraction, required this.showPlayhead,
    required this.loopBars, required this.attention, required this.markFill, required this.markLine, required this.playhead});
  final List<BarBox> boxes;
  final int current;
  final double fraction;
  final bool showPlayhead;
  final Set<int> loopBars;
  final Color attention, markFill, markLine, playhead;

  @override
  void paint(Canvas canvas, Size size) {
    Rect scaled(Rect r) => Rect.fromLTRB(r.left * size.width, r.top * size.height, r.right * size.width, r.bottom * size.height);
    for (final b in boxes) {
      if (!loopBars.contains(b.measure)) continue;
      final r = scaled(b.rect);
      canvas.drawRect(r, Paint()..color = attention.withValues(alpha: 0.07));
      canvas.drawLine(r.bottomLeft + const Offset(0, 3), r.bottomRight + const Offset(0, 3),
        Paint()..color = attention..strokeWidth = 3);
    }
    for (final b in boxes) {
      if (b.measure != current) continue;
      final r = scaled(b.rect).inflate(1);
      final rounded = RRect.fromRectAndRadius(r, const Radius.circular(4));
      canvas.drawRRect(rounded, Paint()..color = markFill);
      canvas.drawRRect(rounded, Paint()..color = markLine..style = PaintingStyle.stroke..strokeWidth = 1.5);
      if (showPlayhead) {
        final x = b.xAt(fraction) * size.width;
        canvas.drawLine(Offset(x, r.top - 4), Offset(x, r.bottom + 4),
          Paint()..color = playhead..strokeWidth = 2.5..strokeCap = StrokeCap.round);
      }
    }
  }

  @override
  bool shouldRepaint(_BarPainter old) => old.current != current || old.fraction != fraction ||
    old.showPlayhead != showPlayhead || old.markFill != markFill || old.playhead != playhead || !identical(old.boxes, boxes) || old.loopBars.length != loopBars.length ||
    !old.loopBars.containsAll(loopBars);
}

/// Recognized note heads as thin gray rings over the printed ones. A ring
/// beside an empty spot (or a printed head without a ring) shows where the
/// recognition differs from the page.
class _NotePainter extends CustomPainter {
  _NotePainter(this.marks);
  final List<NoteMark> marks;
  static const ink = Color(0xC0485066);

  @override
  void paint(Canvas canvas, Size size) {
    final ring = Paint()..color = ink..style = PaintingStyle.stroke..strokeWidth = 1.1;
    // Heads not found on the page get a heavier ring to catch the eye.
    final heavy = Paint()..color = ink..style = PaintingStyle.stroke..strokeWidth = 2.2;
    final ledger = Paint()..color = ink..strokeWidth = 0.9;
    for (final m in marks) {
      if (m.rest) continue;
      final c = Offset(m.center.dx * size.width, m.center.dy * size.height);
      final w = m.size.width * size.width, h = m.size.height * size.height;
      canvas.drawOval(Rect.fromCenter(center: c, width: w, height: h), m.suspect ? heavy : ring);
      for (final y in m.ledgers) {
        canvas.drawLine(Offset(c.dx - w * 0.8, y * size.height), Offset(c.dx + w * 0.8, y * size.height), ledger);
      }
      if (m.accidental.isNotEmpty) {
        final tp = TextPainter(text: TextSpan(text: m.accidental, style: TextStyle(color: ink, fontSize: h * 1.5, height: 1)),
          textDirection: TextDirection.ltr)..layout();
        // Above-left of the head, clear of the printed accidental.
        tp.paint(canvas, Offset(c.dx - w * 0.5 - tp.width, c.dy - h * 0.5 - tp.height * 0.9));
      }
    }
  }

  @override
  bool shouldRepaint(_NotePainter old) => !identical(old.marks, marks);
}

/// The notes and rests sounding now, filled in the playhead color, so a
/// wrong note shows as a filled ring away from the printed head while it plays.
class _ActivePainter extends CustomPainter {
  _ActivePainter({required this.marks, required this.measure, required this.fraction, required this.color});
  final List<NoteMark> marks;
  final int measure;
  final double fraction;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final fill = Paint()..color = color.withValues(alpha: 0.55);
    final ring = Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 2;
    for (final m in marks) {
      if (!m.soundsAt(measure, fraction)) continue;
      final r = Rect.fromCenter(center: Offset(m.center.dx * size.width, m.center.dy * size.height),
        width: m.size.width * size.width, height: m.size.height * size.height);
      if (m.rest) {
        final bar = RRect.fromRectAndRadius(r, Radius.circular(r.height / 2));
        canvas.drawRRect(bar, fill);
        canvas.drawRRect(bar, ring);
      } else {
        canvas.drawOval(r.inflate(1), fill);
        canvas.drawOval(r.inflate(1), ring);
      }
    }
  }

  @override
  bool shouldRepaint(_ActivePainter old) => old.measure != measure || old.fraction != fraction ||
    old.color != color || !identical(old.marks, marks);
}

/// Bar grid for scores without a linked PDF; tap a bar to move there.
class MeasureGrid extends StatelessWidget {
  const MeasureGrid({super.key, required this.session});
  final PracticeSession session;
  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    final count = session.measureCount;
    final current = session.currentMeasure;
    return GridView.builder(
      padding: const EdgeInsets.all(16),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 76, mainAxisSpacing: 8, crossAxisSpacing: 8, childAspectRatio: 1.15),
      itemCount: count,
      itemBuilder: (context, i) {
        final selected = i == current;
        return Material(
          color: selected ? c.nowFill : c.surface,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(borderRadius: BorderRadius.circular(10), onTap: () => session.seekToMeasure(i),
            child: Center(child: Text(session.measureLabel(i), style: Theme.of(context).textTheme.titleMedium!.copyWith(
              color: selected ? c.onNow : c.label)))),
        );
      },
    );
  }
}
