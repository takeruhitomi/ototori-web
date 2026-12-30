import 'dart:convert';

import 'package:choir_mobile/app/app_settings.dart';
import 'package:choir_mobile/app/settings_tab.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

const omr = MethodChannel('jp.choiromr.mobile/omr');
const score = MethodChannel('jp.choiromr.mobile/score');

/// Answers the four browser data calls and records them.
class FakeBrowser {
  final calls = <String>[];
  bool cached = true;
  int orphans = 2;
  PlatformException? failure;

  void install(WidgetTester tester) {
    final messenger = tester.binding.defaultBinaryMessenger;
    addTearDown(() {
      messenger.setMockMethodCallHandler(omr, null);
      messenger.setMockMethodCallHandler(score, null);
    });
    messenger.setMockMethodCallHandler(omr, _handle);
    messenger.setMockMethodCallHandler(score, _handle);
  }

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'runtimeInfo':
        return {'loaded': cached, 'backend': cached ? 'webgpu' : null, 'providers': null, 'decWorkers': 2,
          'isolated': true, 'modelsCached': cached, 'cachedModels': cached ? 3 : 0, 'totalModels': 3};
      case 'storageSummary':
        return {'projects': 4, 'pdfs': 3, 'pdfBytes': 24500000, 'recognitionPages': 9, 'conversions': 1,
          'orphanPdfs': orphans, 'orphanRecognitionPages': orphans, 'quotaBytes': 2000000000, 'usageBytes': 210000000};
      case 'cleanupStorage':
        if (failure != null) throw failure!;
        final removed = orphans;
        orphans = 0;
        return {'removedPdfs': removed, 'removedRecognitionPages': removed};
      case 'clearModelCache':
        if (failure != null) throw failure!;
        cached = false;
        return true;
    }
    fail('Unexpected ${call.method}');
  }
}

Future<void> pumpSettings(WidgetTester tester, Harness h, {required bool web}) async {
  tester.view.physicalSize = const Size(420, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  h.conversion.modelsReady = true;
  await tester.pumpWidget(h.wrap(SettingsTab(webOverride: web)));
  await tester.pumpAndSettle();
}

Future<void> tapText(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the web settings show the browser copy, model cache and stored data', (tester) async {
    FakeBrowser().install(tester);
    await pumpSettings(tester, Harness(), web: true);
    expect(find.text('0.3.4'), findsOneWidget);
    expect(find.text('ブラウザ版（PC / スマホ）'), findsOneWidget);
    expect(find.text('Android 13以上'), findsNothing);
    expect(find.textContaining('楽譜がサーバーへ送られることはありません'), findsOneWidget);
    expect(find.text('キャッシュ済み (3/3)\n推論: WebGPU'), findsOneWidget);
    expect(find.text('4曲・原譜PDF 3件（24.5 MB）\nブラウザ使用量 210.0 MB（上限の目安 2.0 GB）\n未使用: 原譜PDF 2件・認識キャッシュ 2件'),
      findsOneWidget);
  });

  testWidgets('cleaning up reports the result and reloads the summary', (tester) async {
    final browser = FakeBrowser()..install(tester);
    await pumpSettings(tester, Harness(), web: true);
    await tapText(tester, '未使用データを整理');
    expect(find.text('原譜PDF 2件、認識キャッシュ 2件を削除しました。'), findsOneWidget);
    expect(find.textContaining('未使用:'), findsNothing);
    expect(browser.calls.where((m) => m == 'storageSummary'), hasLength(2));
  });

  testWidgets('the model cache is removed only after confirmation', (tester) async {
    final browser = FakeBrowser()..install(tester);
    await pumpSettings(tester, Harness(), web: true);
    await tapText(tester, '認識モデルキャッシュを削除');
    expect(find.textContaining('約150 MB'), findsOneWidget);
    await tapText(tester, 'キャンセル');
    expect(browser.calls, isNot(contains('clearModelCache')));
    await tapText(tester, '認識モデルキャッシュを削除');
    await tapText(tester, '削除');
    expect(browser.calls, contains('clearModelCache'));
    expect(find.text('認識モデルキャッシュを削除しました。'), findsOneWidget);
    expect(find.text('初回変換時にダウンロード'), findsOneWidget);
  });

  testWidgets('a busy error from the browser is shown and the buttons stay usable', (tester) async {
    final browser = FakeBrowser()
      ..failure = PlatformException(code: 'storage', message: '読み取り中は整理できません。')
      ..install(tester);
    await pumpSettings(tester, Harness(), web: true);
    await tapText(tester, '未使用データを整理');
    expect(find.text('読み取り中は整理できません。'), findsOneWidget);
    await tapText(tester, '未使用データを整理');
    expect(browser.calls.where((m) => m == 'cleanupStorage'), hasLength(2));
  });

  testWidgets('data actions are disabled while converting', (tester) async {
    final browser = FakeBrowser()..install(tester);
    final h = Harness()..conversion.running = true;
    await pumpSettings(tester, h, web: true);
    await tapText(tester, '未使用データを整理');
    await tapText(tester, '認識モデルキャッシュを削除');
    expect(find.byType(AlertDialog), findsNothing);
    expect(browser.calls, ['runtimeInfo', 'storageSummary']);
  });

  testWidgets('the web settings work without the browser handlers', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    for (final channel in [omr, score]) {
      messenger.setMockMethodCallHandler(channel, (call) async => throw MissingPluginException());
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    await pumpSettings(tester, Harness(), web: true);
    expect(find.text('状態を確認できませんでした'), findsOneWidget);
    expect(find.text('利用状況を確認できませんでした'), findsOneWidget);
    await tapText(tester, '未使用データを整理');
    expect(find.text('この環境ではこの操作を使えません。'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the summaries are reloaded when the hidden tab is shown again', (tester) async {
    final browser = FakeBrowser()..install(tester);
    final h = Harness();
    Future<void> show(bool visible) async {
      await tester.pumpWidget(h.wrap(TickerMode(enabled: visible, child: const SettingsTab(webOverride: true))));
      await tester.pumpAndSettle();
    }
    await show(true);
    await show(false);
    await show(true);
    expect(browser.calls.where((m) => m == 'storageSummary'), hasLength(2));
  });

  testWidgets('the overlay strength is loaded, clamped and saved', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    String? stored;
    final saved = <Map>[];
    messenger.setMockMethodCallHandler(score, (call) async {
      if (call.method == 'loadAppSettings') return stored;
      if (call.method == 'saveAppSettings') saved.add(jsonDecode((call.arguments as Map)['text'] as String) as Map);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(score, null));

    for (final (text, value) in [('{}', 1.0), ('{"overlayOpacity":"x"}', 1.0), ('{"overlayOpacity":0.3}', 0.3),
      ('{"overlayOpacity":7}', 1.0), ('{"overlayOpacity":-1}', 0.0)]) {
      stored = text;
      final settings = AppSettings();
      await settings.load();
      expect(settings.overlayOpacity, value, reason: text);
    }

    final h = Harness();
    await pumpSettings(tester, h, web: false);
    final slider = find.byKey(const ValueKey('settings-overlay-opacity'));
    await tester.drag(slider, const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(h.settings.overlayOpacity, 0);
    expect(find.text('0%'), findsOneWidget);
    // Saved once, when the finger lifts.
    expect(saved.map((s) => s['overlayOpacity']), [0]);
    h.settings.setOverlayOpacity(5);
    expect(h.settings.overlayOpacity, 1);
    h.settings.setShowRecognized(false);
    await tester.pumpAndSettle();
    expect(slider, findsNothing);
  });

  testWidgets('the Android settings keep their copy and make no browser calls', (tester) async {
    final browser = FakeBrowser()..install(tester);
    await pumpSettings(tester, Harness(), web: false);
    expect(find.text('Android 13以上'), findsOneWidget);
    expect(find.text('アプリに組み込み済み'), findsOneWidget);
    expect(find.text('ブラウザのデータ'), findsNothing);
    expect(find.text('ブラウザ版（PC / スマホ）'), findsNothing);
    expect(browser.calls, isEmpty);
  });
}
