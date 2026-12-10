import 'dart:async';

import 'package:chaos_todo/on_device_backend.dart';

/// 端末AIクライアントのフェイク（ホリホリの test/ondevice_test.dart の
/// FakeOnDeviceClient が見本）。応答キュー＋呼び出し回数カウントで、
/// 状態機械・リトライ・フォールバックを実機なしで検証する。
class FakeOnDeviceClient implements OnDeviceTextClient {
  OnDeviceStatus status;
  String message;
  List<String> responses;
  Duration statusDelay;
  Duration downloadDelay;
  Duration generateDelay;
  Object? statusError;
  Object? downloadError;
  Object? generateError;

  /// 先に消費される生成エラーのキュー（「1回だけ失敗して回復」の再現用）。
  List<Object> generateErrorQueue;

  /// 生成を止めておく門（キャンセルの検証用）。完了するまで generate が待つ。
  Completer<void>? generateGate;

  int checkStatusCalls = 0;
  int generateCalls = 0;
  int downloadCalls = 0;
  final List<String> prompts = [];

  FakeOnDeviceClient({
    this.status = OnDeviceStatus.available,
    this.message = '',
    List<String>? responses,
    this.statusDelay = Duration.zero,
    this.downloadDelay = Duration.zero,
    this.generateDelay = Duration.zero,
    this.statusError,
    this.downloadError,
    this.generateError,
    List<Object>? generateErrorQueue,
  })  : responses = responses ?? [],
        generateErrorQueue = generateErrorQueue ?? [];

  @override
  Future<OnDeviceCheck> checkStatus() async {
    checkStatusCalls++;
    if (statusDelay > Duration.zero) {
      await Future<void>.delayed(statusDelay);
    }
    if (statusError != null) throw statusError!;
    return OnDeviceCheck(status, message);
  }

  @override
  Future<void> downloadModel() async {
    downloadCalls++;
    if (downloadDelay > Duration.zero) {
      await Future<void>.delayed(downloadDelay);
    }
    if (downloadError != null) throw downloadError!;
    status = OnDeviceStatus.available;
  }

  @override
  Future<String> generate(String prompt) async {
    generateCalls++;
    prompts.add(prompt);
    if (generateGate != null) await generateGate!.future;
    if (generateDelay > Duration.zero) {
      await Future<void>.delayed(generateDelay);
    }
    if (generateErrorQueue.isNotEmpty) throw generateErrorQueue.removeAt(0);
    if (generateError != null) throw generateError!;
    if (responses.isEmpty) throw Exception('no fake response');
    return responses.removeAt(0);
  }
}

/// フェイククライアント＋バックエンド＋AIエンジンの組み立てヘルパー。
OnDeviceBackend backendWith(
  FakeOnDeviceClient client, {
  Duration generateTimeout = const Duration(seconds: 18),
}) {
  return OnDeviceBackend(
    client: client,
    generateTimeout: generateTimeout,
    generationRetryDelay: Duration.zero,
  );
}
