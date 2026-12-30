import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'conversion.dart';
import 'scope.dart';
import 'theme.dart';
import 'widgets.dart';

const appVersion = '0.3.7';

const _omrChannel = MethodChannel('jp.choiromr.mobile/omr');
const _scoreChannel = MethodChannel('jp.choiromr.mobile/score');

class SettingsTab extends StatefulWidget {
  const SettingsTab({super.key, this.webOverride});
  /// Lets VM tests build either variant.
  @visibleForTesting
  final bool? webOverride;
  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  Map<String, Object?>? _runtime, _storage;
  bool _loaded = false, _busy = false;
  bool? _visible;

  bool get _isWeb => widget.webOverride ?? kIsWeb;

  @override
  void initState() {
    super.initState();
    if (_isWeb) _refresh();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The shell keeps this tab alive while hidden; reload when it is shown again.
    final visible = TickerMode.valuesOf(context).enabled;
    if (_isWeb && visible && _visible == false) _refresh();
    _visible = visible;
  }

  Future<Map<String, Object?>?> _query(MethodChannel channel, String method) async {
    try { return await channel.invokeMapMethod<String, Object?>(method); }
    on PlatformException { return null; }
    on MissingPluginException { return null; }
  }

  Future<void> _refresh() async {
    final results = await Future.wait([_query(_omrChannel, 'runtimeInfo'), _query(_scoreChannel, 'storageSummary')]);
    if (!mounted) return;
    setState(() { _runtime = results[0]; _storage = results[1]; _loaded = true; });
  }

  /// Runs a data action, reloads the summaries and reports the outcome.
  Future<void> _run(Future<String> Function() action) async {
    if (_busy) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    String message;
    try { message = await action(); }
    on PlatformException catch (e) { message = e.message ?? '操作できませんでした。'; }
    on MissingPluginException { message = 'この環境ではこの操作を使えません。'; }
    await _refresh();
    if (!mounted) return;
    setState(() => _busy = false);
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _cleanup() => _run(() async {
    final result = await _scoreChannel.invokeMapMethod<String, Object?>('cleanupStorage');
    final pdfs = _int(result?['removedPdfs']), pages = _int(result?['removedRecognitionPages']);
    return pdfs + pages == 0 ? '整理する未使用データはありませんでした。' : '原譜PDF $pdfs件、認識キャッシュ $pages件を削除しました。';
  });

  Future<void> _clearModels(ConversionController conv) async {
    final ok = await confirmDestructive(context, title: '認識モデルキャッシュを削除',
      message: 'このブラウザに保存した認識モデルを削除します。次の変換で約150 MBを再ダウンロードします。保存した曲は消えません。',
      action: '削除');
    if (!ok || !mounted || conv.running) return;
    await _run(() async {
      await _omrChannel.invokeMethod<bool>('clearModelCache');
      return '認識モデルキャッシュを削除しました。';
    });
  }

  static int _int(Object? value) => value is num ? value.toInt() : 0;

  static String _size(num bytes) => bytes >= 1e9 ? '${(bytes / 1e9).toStringAsFixed(1)} GB'
    : bytes >= 1e6 ? '${(bytes / 1e6).toStringAsFixed(1)} MB' : '${(bytes / 1e3).ceil()} KB';

  String _modelStatus(bool? ready) {
    if (ready == false) return '準備できませんでした。ページを再読み込みしてください';
    final info = _runtime;
    if (info == null) return _loaded ? '状態を確認できませんでした' : '確認しています';
    final cached = _int(info['cachedModels']), total = _int(info['totalModels']);
    final loaded = info['loaded'] == true;
    final status = info['modelsCached'] == true ? 'キャッシュ済み ($cached/$total)'
      : loaded ? '読み込み済み（ブラウザには保存されていません）'
      : cached > 0 ? '一部キャッシュ済み ($cached/$total)。残りは初回変換時にダウンロード'
      : '初回変換時にダウンロード';
    final backend = switch (info['backend']) { 'webgpu' => 'WebGPU', 'wasm' => 'WASM', _ => null };
    return loaded && backend != null ? '$status\n推論: $backend' : status;
  }

  String _storageStatus() {
    final s = _storage;
    if (s == null) return _loaded ? '利用状況を確認できませんでした' : '確認しています';
    final usage = s['usageBytes'], quota = s['quotaBytes'];
    final orphanPdfs = _int(s['orphanPdfs']), orphanPages = _int(s['orphanRecognitionPages']);
    return [
      '${_int(s['projects'])}曲・原譜PDF ${_int(s['pdfs'])}件（${_size(_int(s['pdfBytes']))}）',
      if (usage is num) 'ブラウザ使用量 ${_size(usage)}${quota is num ? '（上限の目安 ${_size(quota)}）' : ''}',
      if (orphanPdfs + orphanPages > 0) '未使用: 原譜PDF $orphanPdfs件・認識キャッシュ $orphanPages件',
    ].join('\n');
  }

  @override
  Widget build(BuildContext context) {
    final scope = OtotoriScope.of(context);
    final conv = scope.conversion;
    final settings = scope.settings;
    final c = OtotoriColors.of(context);
    final text = Theme.of(context).textTheme;
    final web = _isWeb;
    return Scaffold(body: CustomScrollView(slivers: [
      SliverAppBar.large(title: const Text('設定'), backgroundColor: c.background),
      SliverToBoxAdapter(child: ListenableBuilder(listenable: settings, builder: (context, _) => Column(children: [
        GroupedSection(header: '外観', footer: '自動では、端末のダークモード設定に合わせます。', children: [
          Padding(padding: const EdgeInsets.all(12), child: SegmentedButton<ThemeMode>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: ThemeMode.system, label: Text('自動')),
              ButtonSegment(value: ThemeMode.light, label: Text('ライト')),
              ButtonSegment(value: ThemeMode.dark, label: Text('ダーク')),
            ],
            selected: {settings.themeMode},
            onSelectionChanged: (v) => settings.setThemeMode(v.first),
          )),
        ]),
        GroupedSection(header: 'カラー', footer: '譜面の紙は白のまま、今の小節の色と再生位置の線の色が変わります。', children: [
          for (final p in OtotoriPalette.all) _PaletteRow(palette: p, selected: settings.palette.id == p.id,
            onTap: () => settings.setPalette(p)),
        ]),
        if (settings.showRecognized) GroupedSection(header: '譜面', footer: '原譜に重ねる音符と五線の濃さです。', children: [
          Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 0), child: Row(children: [
            const Expanded(child: Text('オーバーレイの濃さ')),
            Text('${(settings.overlayOpacity * 100).round()}%', style: text.labelMedium),
          ])),
          Slider(key: const ValueKey('settings-overlay-opacity'), value: settings.overlayOpacity,
            semanticFormatterCallback: (v) => '${(v * 100).round()}%',
            onChanged: (v) => settings.setOverlayOpacity(v, save: false),
            onChangeEnd: (v) => settings.setOverlayOpacity(v)),
        ]),
      ]))),
      SliverToBoxAdapter(child: ListenableBuilder(listenable: conv, builder: (context, _) => GroupedSection(
        header: '楽譜の読み取り',
        footer: web
          ? '認識モデルは初回変換時にブラウザへ自動ダウンロードされ、端末内にキャッシュされます。読み取りはブラウザ内だけで行われ、楽譜がサーバーへ送られることはありません。'
          : '認識モデルはアプリに組み込まれていて、アプリの更新と一緒に新しくなります。読み取りは端末の中だけで行い、楽譜がインターネットへ送られることはありません。',
        children: [
          ListTile(leading: Icon(conv.modelsReady == false ? Icons.error_outline_rounded : Icons.check_circle_rounded,
              color: conv.modelsReady == false ? c.attention : c.parts.tenor),
            title: const Text('認識モデル'),
            subtitle: Text(web ? _modelStatus(conv.modelsReady) : switch (conv.modelsReady) {
              null => '確認しています',
              true => 'アプリに組み込み済み',
              false => '準備できませんでした。アプリを入れ直してください',
            })),
        ]))),
      if (web) SliverToBoxAdapter(child: ListenableBuilder(listenable: conv, builder: (context, _) {
        final locked = conv.running || _busy;
        return GroupedSection(
          header: 'ブラウザのデータ',
          footer: '曲と原譜はこのブラウザに保存されます。サイトのデータを消すと失われるため、大切な曲はライブラリの「書き出す」でバックアップしてください。',
          children: [
            ListTile(leading: const Icon(Icons.storage_rounded), title: const Text('保存しているデータ'),
              subtitle: Text(_storageStatus())),
            ListTile(leading: const Icon(Icons.cleaning_services_rounded), title: const Text('未使用データを整理'),
              subtitle: const Text('どの曲にも使われていない原譜と認識キャッシュを削除します'),
              enabled: !locked, onTap: locked ? null : _cleanup),
            ListTile(leading: const Icon(Icons.delete_outline_rounded), title: const Text('認識モデルキャッシュを削除'),
              subtitle: const Text('次の変換でもう一度ダウンロードします'),
              enabled: !locked, onTap: locked ? null : () => _clearModels(conv)),
          ]);
      })),
      SliverToBoxAdapter(child: GroupedSection(header: 'このアプリについて', children: [
        ListTile(leading: const OtotoriMark(size: 36), title: const Text('音鳥'), subtitle: const Text('合唱の音取りアプリ'),
          trailing: Text(appVersion, style: text.labelMedium)),
        web
          ? const ListTile(title: Text('対応環境'), trailing: Text('ブラウザ版（PC / スマホ）'))
          : const ListTile(title: Text('対応OS'), trailing: Text('Android 13以上')),
        ListTile(title: const Text('ライセンス'), trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => showLicensePage(context: context, applicationName: '音鳥', applicationVersion: appVersion,
            applicationIcon: const Padding(padding: EdgeInsets.all(12), child: OtotoriMark(size: 64)))),
      ])),
      SliverToBoxAdapter(child: Padding(padding: const EdgeInsets.fromLTRB(32, 0, 32, 32), child: Text(
        '自動認識の結果には誤りが含まれることがあります。練習の前に原譜と聴き比べてください。'
        '\nピアノ音源: Salamander Grand Piano / Alexander Holm（CC BY 3.0）', style: text.bodySmall))),
    ]));
  }
}

class _PaletteRow extends StatelessWidget {
  const _PaletteRow({required this.palette, required this.selected, required this.onTap});
  final OtotoriPalette palette;
  final bool selected;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final c = OtotoriColors.of(context);
    final p = palette.of(Theme.of(context).brightness);
    Widget dot(Color color, {Color? border}) => Container(width: 22, height: 22, margin: const EdgeInsets.only(right: 4),
      decoration: BoxDecoration(color: color, shape: BoxShape.circle, border: Border.all(color: border ?? c.separator)));
    return Semantics(selected: selected, child: ListTile(
      onTap: onTap,
      leading: Row(mainAxisSize: MainAxisSize.min, children: [dot(p.tint), dot(p.nowFill), dot(p.background)]),
      title: Text(palette.name),
      subtitle: Text(palette.description),
      trailing: selected ? Icon(Icons.check_rounded, color: c.tint) : null,
    ));
  }
}
