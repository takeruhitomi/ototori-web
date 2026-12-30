import 'package:flutter/material.dart';
import '../score.dart';
import 'bar_model.dart';
import 'practice_session.dart';
import 'theme.dart';
import 'widgets.dart';

const _clefs = [('G', 'ト音記号 (G)'), ('G8vb', 'テノール (G8vb)'), ('F', 'ヘ音記号 (F)')];

/// Major and minor key names from seven flats to seven sharps.
const _keys = ['変ハ長調 / 変イ短調', '変ト長調 / 変ホ短調', '変ニ長調 / 変ロ短調', '変イ長調 / ヘ短調', '変ホ長調 / ハ短調',
  '変ロ長調 / ト短調', 'ヘ長調 / ニ短調', 'ハ長調 / イ短調', 'ト長調 / ホ短調', 'ニ長調 / ロ短調', 'イ長調 / 嬰ヘ短調',
  'ホ長調 / 嬰ハ短調', 'ロ長調 / 嬰ト短調', '嬰ヘ長調 / 嬰ニ短調', '嬰ハ長調 / 嬰イ短調'];

String keyLabel(int fifths) =>
  '${fifths > 0 ? '♯$fifths' : fifths < 0 ? '♭${-fifths}' : '♮'}（${_keys[fifths + 7]}）';

/// Which bars a new clef or key signature applies to.
enum _Scope {
  all('曲全体'), toEnd('この小節から最後まで'), bar('この小節のみ'), toChange('次の調号変更まで');
  const _Scope(this.label);
  final String label;
}

/// Fixes a misread clef or key signature over many bars at once. [measure] is
/// the bar index the scopes start from.
Future<void> showClefKeySheet(BuildContext context, PracticeSession session, {required int measure, int? initialStaff}) async {
  final score = session.score;
  if (score == null || score.staves.isEmpty) return;
  await showOtotoriSheet<void>(context, title: '音部記号・調号を直す',
    builder: (_) => _ClefKeyForm(session: session, score: score, measure: measure, staff: initialStaff ?? 0));
}

class _ClefKeyForm extends StatefulWidget {
  const _ClefKeyForm({required this.session, required this.score, required this.measure, required this.staff});
  final PracticeSession session;
  final ScoreDocument score;
  final int measure, staff;
  @override
  State<_ClefKeyForm> createState() => _ClefKeyFormState();
}

class _ClefKeyFormState extends State<_ClefKeyForm> {
  bool _keyTab = false;
  late int _staff = widget.staff;
  late String _clef = _currentClef;
  _Scope _clefScope = _Scope.all, _keyScope = _Scope.all;
  late final int _currentKey = _keyAt(widget.measure);
  late int _key = _currentKey;

  ScoreDocument get _score => widget.score;
  int get _count => _score.measures(_staff).length;
  String get _currentClef => widget.measure < _count ? _score.clefOf(_staff, widget.measure) : 'G';

  int get _keyBars => _score.measures(widget.staff).length;
  int _keyAt(int m) => m < _keyBars ? _score.fifthsOf(widget.staff, m) : 0;

  /// Last bar before the key signature changes after [_ClefKeyForm.measure].
  int get _beforeChange {
    for (var m = widget.measure + 1; m < _keyBars; m++) {
      if (_keyAt(m) != _currentKey) return m - 1;
    }
    return _keyBars - 1;
  }

  (int, int) _range(_Scope scope, int count) => switch (scope) {
    _Scope.all => (0, count - 1),
    _Scope.toEnd => (widget.measure, count - 1),
    _Scope.bar => (widget.measure, widget.measure),
    _Scope.toChange => (widget.measure, _beforeChange),
  };

  void _apply() {
    final s = widget.session;
    if (!identical(s.score, _score)) { Navigator.pop(context); return; }
    final revision = _score.revision;
    final scope = _keyTab ? _keyScope : _clefScope;
    final bool done;
    final String what;
    if (_keyTab) {
      final count = _score.staves.fold(0, (n, v) => (v['measures'] as List).length > n ? (v['measures'] as List).length : n);
      final (from, to) = _range(scope, count);
      done = s.edit((d) => d.setKeySignatureRange(from, to, _key));
      what = '調号を${keyLabel(_key)}に';
    } else {
      final (from, to) = _range(scope, _count);
      done = s.edit((d) => d.setClefRange(_staff, from, to, _clef));
      what = '${staffName(_score, _staff)}の音部記号を${_clefs.firstWhere((v) => v.$1 == _clef).$2}に';
    }
    if (!done) return;
    Navigator.pop(context);
    s.notice(_score.revision == revision ? 'すでにこの設定です。変更はありません。' : '$what直しました（${scope.label}）。');
  }

  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    final text = Theme.of(context).textTheme;
    Widget heading(String label) => Padding(padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Text(label, style: text.titleSmall!.copyWith(color: c.secondaryLabel)));
    Widget chips<T>(List<(T, String)> choices, T selected, ValueChanged<T> onSelect) => Wrap(spacing: 8, runSpacing: 8, children: [
      for (final (value, label) in choices) ChoiceChip(label: Text(label), selected: value == selected,
        labelStyle: TextStyle(color: value == selected ? c.onTint : c.label),
        onSelected: (_) => onSelect(value)),
    ]);
    List<(_Scope, String)> scopes(List<_Scope> values) => [for (final v in values) (v, v.label)];
    final number = widget.session.measureLabel(widget.measure);
    return ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(20, 4, 20, 20), children: [
      SegmentedButton<bool>(showSelectedIcon: false,
        segments: const [ButtonSegment(value: false, label: Text('音部記号')), ButtonSegment(value: true, label: Text('調号'))],
        selected: {_keyTab}, onSelectionChanged: (v) => setState(() => _keyTab = v.first)),
      if (!_keyTab) ...[
        heading('パート'),
        chips([for (var i = 0; i < _score.staves.length; i++) (i, staffName(_score, i))], _staff,
          (v) => setState(() { _staff = v; _clef = _currentClef; })),
        heading('音部記号'),
        chips(_clefs, _clef, (v) => setState(() => _clef = v)),
        heading('範囲（いまは$number小節）'),
        chips(scopes(const [_Scope.all, _Scope.toEnd, _Scope.bar]), _clefScope, (v) => setState(() => _clefScope = v)),
      ] else ...[
        heading('調号'),
        DropdownButtonFormField<int>(key: const ValueKey('key-signature'), initialValue: _key, isExpanded: true,
          items: [for (var f = 7; f >= -7; f--) DropdownMenuItem(value: f, child: Text(keyLabel(f)))],
          onChanged: (v) => setState(() => _key = v!)),
        heading('範囲（いまは$number小節）'),
        chips(scopes(const [_Scope.all, _Scope.toEnd, _Scope.toChange]), _keyScope, (v) => setState(() => _keyScope = v)),
      ],
      const SizedBox(height: 16),
      Text(_keyTab ? '全パートに適用します。五線上の位置は変えず、新しい調号に合わせて音の高さを再計算します。'
        : '五線上の音符の位置は変えず、新しい音部記号で音の高さだけを再計算します（元に戻せます）。', style: text.bodySmall),
      const SizedBox(height: 16),
      FilledButton(onPressed: _keyTab || _clefs.any((v) => v.$1 == _clef) ? _apply : null, child: const Text('適用')),
    ]);
  }
}
