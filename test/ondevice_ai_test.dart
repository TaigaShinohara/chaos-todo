import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chaos_todo/engine.dart';
import 'package:chaos_todo/graph_models.dart';
import 'package:chaos_todo/graph_store.dart';
import 'package:chaos_todo/on_device_backend.dart';

import 'fake_on_device_client.dart';

/// 端末AI経路の契約テスト（v0.6.0〜: flutter_device_ai プラグイン経路）。
/// フェイククライアントで「状態→生成→パース→検証→フォールバック」の
/// 流れと、生成元ラベルが正直に付くことを担保する。
/// 旧版（〜v0.5.3）は自前 MethodChannel のモックで検証していたが、
/// チャンネル廃止に伴いフェイククライアント方式へ移行した。

final _now = DateTime(2026, 12, 6, 10, 0);

GraphData twoTaskData() {
  return GraphData(tasks: [
    TaskNode(
      id: 'a',
      text: '牛乳を買う',
      createdAt: DateTime(2026, 12, 5, 9),
    ),
    TaskNode(
      id: 'b',
      text: 'パン屋に寄る',
      createdAt: DateTime(2026, 12, 5, 10),
    ),
  ]);
}

String aiJsonForTwoTasks() {
  return jsonEncode({
    'placements': [
      {
        'taskId': 'a',
        'goalId': null,
        'after': <String>[],
        'before': ['b'],
        'reason': '先に寄れるから',
      },
      {
        'taskId': 'b',
        'goalId': null,
        'after': ['a'],
        'before': <String>[],
        'reason': '帰り道だから',
      },
    ],
    'goalProposal': null,
  });
}

/// フェイククライアントを仕込んだ実エンジン＋ストア。
/// 状態確認も同じバックエンド経由（checkAvailability）にする。
GraphStore storeWithFake(FakeOnDeviceClient fake, GraphData data) {
  final backend = backendWith(fake);
  final engine = OnDeviceAiEngine(backend: backend);
  final store = GraphStore(
    clock: () => _now,
    aiEngine: engine,
    aiAvailability: engine.checkAvailability,
  );
  store.seedData(data);
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('OnDeviceAiEngine.mapAvailability の状態写像', () {
    test('4状態がそのまま写る', () {
      expect(OnDeviceAiEngine.mapAvailability(OnDeviceStatus.available),
          AiAvailability.available);
      expect(OnDeviceAiEngine.mapAvailability(OnDeviceStatus.needsDownload),
          AiAvailability.downloadable);
      expect(OnDeviceAiEngine.mapAvailability(OnDeviceStatus.unavailable),
          AiAvailability.unavailable);
      expect(OnDeviceAiEngine.mapAvailability(OnDeviceStatus.checkFailed),
          AiAvailability.unknown);
    });
  });

  group('整理フロー（実AIエンジン＋フェイククライアント）', () {
    test('available: 端末AIの出力が提案になり、生成元は ai', () async {
      final fake = FakeOnDeviceClient(responses: [aiJsonForTwoTasks()]);
      final store = storeWithFake(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      expect(fake.generateCalls, 1);
      expect(store.pendingProposals.length, 2);
      expect(store.pendingProposals.every((p) => p.source == 'ai'), isTrue);
      expect(store.aiUnavailable, isFalse);
    });

    test('needsDownload: 通常フローではDLも生成もせずルールへ（v0.6.0の新方針）',
        () async {
      final fake = FakeOnDeviceClient(
        status: OnDeviceStatus.needsDownload,
        responses: [aiJsonForTwoTasks()],
      );
      final store = storeWithFake(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      // ガイドの必須要件: モデルDLは設定画面からだけ。通常フローは
      // 未準備なら例外にしてルールへ倒す（旧版は生成側でDL完了を
      // 待っていたが、その挙動は廃止した）。
      expect(fake.downloadCalls, 0);
      expect(fake.generateCalls, 0);
      expect(store.pendingProposals, isNotEmpty);
      expect(store.pendingProposals.every((p) => p.source == 'rule'), isTrue);
    });

    test('unavailable: AIを試さずルールへ。生成元は rule で aiUnavailable が立つ',
        () async {
      final fake = FakeOnDeviceClient(
        status: OnDeviceStatus.unavailable,
        responses: [aiJsonForTwoTasks()],
      );
      final store = storeWithFake(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      expect(fake.generateCalls, 0);
      expect(store.pendingProposals, isNotEmpty);
      expect(store.pendingProposals.every((p) => p.source == 'rule'), isTrue);
      expect(store.aiUnavailable, isTrue);
    });

    test('checkFailed: probe で生成を試し、成功すれば生成元は ai', () async {
      final fake = FakeOnDeviceClient(
        status: OnDeviceStatus.checkFailed,
        message: 'Could not query AICore: null',
        responses: [aiJsonForTwoTasks()],
      );
      final store = storeWithFake(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      expect(fake.generateCalls, 1);
      expect(store.pendingProposals.length, 2);
      expect(store.pendingProposals.every((p) => p.source == 'ai'), isTrue);
    });

    test('生成の途中で失敗（例外）→ ルールへフォールバックし、生成元は rule',
        () async {
      final fake = FakeOnDeviceClient(
        generateError: Exception('native boom'),
      );
      final store = storeWithFake(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      expect(store.pendingProposals, isNotEmpty);
      expect(store.pendingProposals.every((p) => p.source == 'rule'), isTrue);
      // AI自体は「使える」端末なので、「使えなかった」の添え書きは付かない。
      expect(store.aiUnavailable, isFalse);
    });

    test('壊れたJSONが返り続けたら AI 出力は使わず、生成元は rule', () async {
      final fake = FakeOnDeviceClient(
        responses: ['{"placements":[{"taskId":"nope"}]}', 'not json'],
      );
      final store = storeWithFake(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      expect(store.pendingProposals, isNotEmpty);
      expect(store.pendingProposals.every((p) => p.source == 'rule'), isTrue);
    });

    test('検証で全件落ちる出力（幻覚IDのみ）はルールへ', () async {
      // パースは通るが検証で全件落ちるケース: 配置案が1件も残らない。
      final fake = FakeOnDeviceClient(
        responses: [
          jsonEncode({
            'placements': [
              {
                'taskId': 'ghost',
                'goalId': null,
                'after': <String>[],
                'before': <String>[],
                'reason': '幻覚',
              },
            ],
            'goalProposal': null,
          }),
        ],
      );
      final store = storeWithFake(fake, twoTaskData());
      await store.organizeTasks({'a', 'b'});
      expect(store.pendingProposals, isNotEmpty);
      expect(store.pendingProposals.every((p) => p.source == 'rule'), isTrue);
    });
  });
}
