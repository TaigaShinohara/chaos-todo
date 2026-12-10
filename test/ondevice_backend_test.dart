import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_device_ai/flutter_device_ai.dart';
import 'package:flutter_device_ai/flutter_device_ai_platform_interface.dart';
import 'package:flutter_device_ai/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:chaos_todo/on_device_backend.dart';

import 'fake_on_device_client.dart';

/// v0.6.0 で移植した端末AIバックエンド（ホリホリの on_device_backend が
/// 正本）のテスト。クライアント層はプラグイン付属の
/// FakeOnDeviceAiPlatform で、状態機械は FakeOnDeviceClient で検証する。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('FlutterOnDeviceClient（プラグインのフェイク基盤）', () {
    late FakeOnDeviceAiPlatform platform;

    void installPlatform({
      required ModelFeatureStatus status,
      AvailabilityReason reason = AvailabilityReason.ready,
      String message = '',
      String Function(String prompt)? responder,
    }) {
      platform = FakeOnDeviceAiPlatform(
        availability: OnDeviceAiAvailability(
          status: status,
          reason: reason,
          message: message,
        ),
        responder: responder == null
            ? null
            : (prompt, _) async => responder(prompt),
      );
      FlutterDeviceAiPlatform.instance = platform;
    }

    test('available → OnDeviceStatus.available', () async {
      installPlatform(status: ModelFeatureStatus.available);
      final client = FlutterOnDeviceClient();
      expect((await client.checkStatus()).status, OnDeviceStatus.available);
    });

    test('downloadable → needsDownload', () async {
      installPlatform(status: ModelFeatureStatus.downloadable);
      final client = FlutterOnDeviceClient();
      expect(
          (await client.checkStatus()).status, OnDeviceStatus.needsDownload);
    });

    test('unavailable（理由 unknown）→ checkFailed', () async {
      installPlatform(
        status: ModelFeatureStatus.unavailable,
        reason: AvailabilityReason.unknown,
        message: 'Could not query AICore: null',
      );
      final client = FlutterOnDeviceClient();
      final check = await client.checkStatus();
      expect(check.status, OnDeviceStatus.checkFailed);
      expect(check.message, contains('Could not query AICore'));
    });

    test('unavailable（理由あり）→ unavailable', () async {
      installPlatform(
        status: ModelFeatureStatus.unavailable,
        reason: AvailabilityReason.deviceNotEligible,
      );
      // unknown 以外の理由つき unavailable は、そのまま unavailable 扱い。
      final client = FlutterOnDeviceClient();
      expect(
          (await client.checkStatus()).status, OnDeviceStatus.unavailable);
    });

    test('生成: 応答テキストが返る', () async {
      installPlatform(
        status: ModelFeatureStatus.available,
        responder: (prompt) => '応答: $prompt',
      );
      final client = FlutterOnDeviceClient();
      expect(await client.generate('テスト'), '応答: テスト');
    });

    test('downloadModel: 進捗が流れ、完了で戻る', () async {
      installPlatform(status: ModelFeatureStatus.downloadable);
      platform.downloadEvents = const [
        ModelDownloadStatus(status: ModelFeatureStatus.downloading, progress: 0.5),
        ModelDownloadStatus(status: ModelFeatureStatus.available, progress: 1),
      ];
      // DL後は状態も available を返すよう差し替える。
      final progress = <double?>[];
      final client = FlutterOnDeviceClient(onDownloadProgress: progress.add);
      await client.downloadModel();
      expect(progress, contains(0.5));
      expect(progress.last, isNull); // 終了時は不確定に戻す
    });
  });

  group('OnDeviceBackend の状態機械（フェイククライアント）', () {
    Future<String> runText(OnDeviceBackend backend) {
      return backend.runGeneration<String>(
        (budget) => 'プロンプト',
        (text, budget) => text.isEmpty ? null : text,
      );
    }

    test('available: 生成が通り、パース結果が返る', () async {
      final fake = FakeOnDeviceClient(responses: ['答え']);
      final backend = backendWith(fake);
      expect(await runText(backend), '答え');
      expect(fake.generateCalls, 1);
      expect(backend.lastStatus, OnDeviceStatus.available);
    });

    test('パース失敗 → 再生成して2回目で成功する', () async {
      final fake = FakeOnDeviceClient(responses: ['', '答え']);
      final backend = backendWith(fake);
      expect(await runText(backend), '答え');
      expect(fake.generateCalls, 2);
    });

    test('パース失敗が続くと例外（呼び出し側がルールへ倒す）', () async {
      final fake = FakeOnDeviceClient(responses: ['', '']);
      final backend = backendWith(fake);
      await expectLater(
          runText(backend), throwsA(isA<OnDeviceException>()));
      expect(fake.generateCalls, 2);
    });

    test('needsDownload: 通常フローではDLせず例外、生成もしない', () async {
      final fake =
          FakeOnDeviceClient(status: OnDeviceStatus.needsDownload);
      final backend = backendWith(fake);
      await expectLater(
          runText(backend), throwsA(isA<OnDeviceException>()));
      expect(fake.downloadCalls, 0);
      expect(fake.generateCalls, 0);
      expect(backend.lastError, contains('モデルを準備'));
    });

    test('unavailable: 生成を試さず例外', () async {
      final fake = FakeOnDeviceClient(
        status: OnDeviceStatus.unavailable,
        message: 'この端末では使えません',
      );
      final backend = backendWith(fake);
      await expectLater(
          runText(backend), throwsA(isA<OnDeviceException>()));
      expect(fake.generateCalls, 0);
    });

    test('checkFailed: probe で実際に生成を試し、成功したら利用可へ昇格',
        () async {
      final fake = FakeOnDeviceClient(
        status: OnDeviceStatus.checkFailed,
        message: 'Could not query AICore: null',
        responses: ['答え'],
      );
      final backend = backendWith(fake);
      expect(await runText(backend), '答え');
      expect(fake.generateCalls, 1);
      expect(backend.lastStatus, OnDeviceStatus.available);
    });

    test('生成例外（AICore初回失敗）→ 1回だけ再試行して回復する', () async {
      final fake = FakeOnDeviceClient(
        responses: ['答え'],
        generateErrorQueue: [
          const OnDeviceAiGenerationException('AICore init failed'),
        ],
      );
      final backend = backendWith(fake);
      expect(await runText(backend), '答え');
      expect(fake.generateCalls, 2);
      // 回復しても、失敗の詳細は診断用に残る。
      expect(backend.lastGenerationErrorDetail, contains('GENERATION_FAILED'));
      expect(backend.lastGenerationErrorDetail, contains('AICore init failed'));
    });

    test('生成例外が2回続くと例外になり、詳細が保全される', () async {
      final fake = FakeOnDeviceClient(
        generateError: const OnDeviceAiGenerationException('boom'),
      );
      final backend = backendWith(fake);
      await expectLater(
          runText(backend), throwsA(isA<OnDeviceException>()));
      expect(fake.generateCalls, 2); // 初回＋再試行1回
      expect(backend.lastGenerationErrorDetail, contains('boom'));
      // ユーザー向け文面にはネイティブの生メッセージを出さない。
      expect(backend.lastError, isNot(contains('boom')));
    });

    test('生成全体のタイムアウトは例外になる', () async {
      final fake = FakeOnDeviceClient(
        responses: ['答え'],
        generateDelay: const Duration(milliseconds: 300),
      );
      final backend = backendWith(
        fake,
        generateTimeout: const Duration(milliseconds: 50),
      );
      await expectLater(
          runText(backend), throwsA(isA<OnDeviceException>()));
      expect(backend.lastError, contains('時間内に応答がありませんでした'));
    });

    test('キャンセル: 生成待ちの間に cancelPending すると AiCancelled', () async {
      final fake = FakeOnDeviceClient(responses: ['答え']);
      fake.generateGate = Completer<void>();
      final backend = backendWith(fake);
      final future = runText(backend);
      // 生成に入るまで待つ。
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(fake.generateCalls, 1);
      backend.cancelPending();
      fake.generateGate!.complete();
      await expectLater(future, throwsA(isA<AiCancelled>()));
    });

    test('prepareModel: needsDownload ならDLして available になる', () async {
      final fake =
          FakeOnDeviceClient(status: OnDeviceStatus.needsDownload);
      final backend = backendWith(fake);
      final check = await backend.prepareModel();
      expect(check.status, OnDeviceStatus.available);
      expect(fake.downloadCalls, 1);
      expect(backend.lastStatus, OnDeviceStatus.available);
    });

    test('prepareModel: available ならDLしない', () async {
      final fake = FakeOnDeviceClient();
      final backend = backendWith(fake);
      await backend.prepareModel();
      expect(fake.downloadCalls, 0);
    });

    test('prepareModel: DLに失敗したら例外で、理由が残る', () async {
      final fake = FakeOnDeviceClient(
        status: OnDeviceStatus.needsDownload,
        downloadError: const OnDeviceException('モデルを取得できませんでした。'),
      );
      final backend = backendWith(fake);
      await expectLater(
          backend.prepareModel(), throwsA(isA<OnDeviceException>()));
      expect(backend.lastError, contains('モデルを取得できませんでした'));
    });

    test('diagnose: 状態確認が例外でも checkFailed で返る（投げない）',
        () async {
      final fake = FakeOnDeviceClient(statusError: Exception('native down'));
      final backend = backendWith(fake);
      final check = await backend.diagnose();
      expect(check.status, OnDeviceStatus.checkFailed);
      expect(backend.lastStatus, OnDeviceStatus.checkFailed);
    });

    test('diagnose: 状態確認が遅いとタイムアウトで checkFailed', () async {
      final fake = FakeOnDeviceClient(
        statusDelay: const Duration(milliseconds: 300),
      );
      final backend = OnDeviceBackend(
        client: fake,
        statusTimeout: const Duration(milliseconds: 50),
        generationRetryDelay: Duration.zero,
      );
      final check = await backend.diagnose();
      expect(check.status, OnDeviceStatus.checkFailed);
      expect(check.message, contains('時間内に応答がありませんでした'));
    });

    test('状態キャッシュ: unavailable は確定状態として再確認を省く', () async {
      final fake = FakeOnDeviceClient(status: OnDeviceStatus.unavailable);
      final backend = backendWith(fake);
      await expectLater(
          runText(backend), throwsA(isA<OnDeviceException>()));
      await expectLater(
          runText(backend), throwsA(isA<OnDeviceException>()));
      // 1回目の結果がキャッシュされ、2回目は checkStatus を呼ばない。
      expect(fake.checkStatusCalls, 1);
    });
  });
}
