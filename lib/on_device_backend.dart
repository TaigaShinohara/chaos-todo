import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_device_ai/flutter_device_ai.dart';
import 'package:flutter_device_ai/flutter_device_ai_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 端末AIまわりの移植層（v0.6.0〜）。
///
/// アイデアホリホリ（~/workspace/idea-stock の lib/on_device_backend.dart）で
/// 実機動作している仕組みを、カオスtodo 用に移植したもの。正本ガイドは
/// ~/workspace/your_files/端末AI組み込みガイド_ホリホリからカオスTODOへ.md。
///
/// 要点:
/// 1. 生成は flutter_device_ai プラグインに任せる（自前 MethodChannel で
///    AICore を直叩きしない。旧経路は v0.5.3 まで native_bridge.dart に
///    あったが廃止した）。
/// 2. プラグインの上に「状態機械＋リトライ＋寛容パース」の層を被せる。
///    生のプラグイン呼び出しだけだと実機で静かに死ぬ。
/// 3. 失敗は例外（[OnDeviceException]）にして、呼び出し側が必ず次の手段
///    （ルールベース）へ倒す。端末AIは「使えたら使う」もの。
/// 4. 通常フローではモデルを勝手にダウンロードしない。DL は設定画面の
///    「モデルを準備」からだけ行う。

/// 生成・準備のキャンセルを表す例外（ホリホリの AiCancelled と同じ型）。
class AiCancelled implements Exception {
  const AiCancelled();
}

String get onDeviceModelName => defaultTargetPlatform == TargetPlatform.iOS
    ? 'Apple Intelligence'
    : 'Gemini Nano';

String get onDeviceServiceName => defaultTargetPlatform == TargetPlatform.iOS
    ? 'Apple Intelligence'
    : 'AICore';

bool get _usesNativeSchemas =>
    defaultTargetPlatform == TargetPlatform.iOS ||
    defaultTargetPlatform == TargetPlatform.macOS;

/// プロンプト予算（ホリホリの Prompts.nanoBudget / compactNanoBudget と
/// 同じ値）。カオス側では「予算が満額なら通常プロンプト、縮んだら
/// 簡易プロンプト」の切り替え目安として使う（engine.dart 側）。
const int kAiFullBudget = 1550;
const int kAiCompactBudget = 750;

/// 端末AIの利用可否（GraphStore の表示・分岐用）。
/// 旧 native_bridge.dart の自前チャンネル時代からある語彙で、
/// v0.6.0 からは [OnDeviceAiEngine.mapAvailability] が
/// [OnDeviceStatus] から写して作る。
/// unknown は「状態を取れなかった」。その場合は生成を試みて、
/// 駄目ならフォールバックする。
enum AiAvailability { available, downloadable, unavailable, unknown }

enum OnDeviceStatus { available, needsDownload, unavailable, checkFailed }

enum OnDeviceLifecycle {
  idle,
  checking,
  ready,
  downloadable,
  downloading,
  unavailable,
  timedOut,
  cancelled,
}

class OnDeviceCheck {
  final OnDeviceStatus status;
  final String message;
  const OnDeviceCheck(this.status, [this.message = '']);
}

/// 端末AIクライアントの抽象（テストではフェイクに差し替える）。
abstract class OnDeviceTextClient {
  Future<OnDeviceCheck> checkStatus();
  Future<void> downloadModel();
  Future<String> generate(String prompt);
}

class FlutterOnDeviceClient implements OnDeviceTextClient {
  final FlutterDeviceAi _ai;
  final bool _useCustomAi;
  final void Function(double?)? onDownloadProgress;
  final Duration countTimeout;
  StreamIterator<ModelDownloadStatus>? _download;
  Future<void> Function()? _closeActiveSession;
  int _revision = 0;

  FlutterOnDeviceClient({
    FlutterDeviceAi? ai,
    this.onDownloadProgress,
    this.countTimeout = const Duration(seconds: 2),
  }) : _ai = ai ?? FlutterDeviceAi.withFallback(),
       _useCustomAi = ai != null;

  void _checkCurrent(int revision) {
    if (revision != _revision) throw const AiCancelled();
  }

  @override
  Future<OnDeviceCheck> checkStatus() async {
    final availability = await _ai.availability();
    final isIosNotReady =
        defaultTargetPlatform == TargetPlatform.iOS &&
        (availability.status == ModelFeatureStatus.downloadable ||
            availability.status == ModelFeatureStatus.downloading);
    final status = switch (availability.status) {
      ModelFeatureStatus.available => OnDeviceStatus.available,
      ModelFeatureStatus.downloadable || ModelFeatureStatus.downloading =>
        isIosNotReady
            ? OnDeviceStatus.unavailable
            : OnDeviceStatus.needsDownload,
      ModelFeatureStatus.unavailable
          when availability.reason == AvailabilityReason.unknown =>
        OnDeviceStatus.checkFailed,
      ModelFeatureStatus.unavailable => OnDeviceStatus.unavailable,
    };
    final message = isIosNotReady
        ? 'Apple Intelligence の準備が完了していない可能性があります。端末の設定を確認してください。'
        : availability.message;
    return OnDeviceCheck(status, message);
  }

  @override
  Future<void> downloadModel() async {
    final revision = _revision;
    final iterator = StreamIterator(_ai.downloadModel());
    _download = iterator;
    try {
      while (await iterator.moveNext()) {
        _checkCurrent(revision);
        final event = iterator.current;
        if (event.status == ModelFeatureStatus.available) return;
        if (event.status == ModelFeatureStatus.unavailable) {
          throw const OnDeviceException('モデルを取得できませんでした。');
        }
        onDownloadProgress?.call(event.progress?.clamp(0.0, 1.0));
      }
      _checkCurrent(revision);
      if ((await checkStatus()).status != OnDeviceStatus.available) {
        throw const OnDeviceException('モデルの取得が完了しませんでした。');
      }
      _checkCurrent(revision);
    } finally {
      if (identical(_download, iterator)) _download = null;
      await iterator.cancel();
      if (revision == _revision) onDownloadProgress?.call(null);
    }
  }

  @override
  Future<String> generate(
    String prompt, {
    Map<String, Object>? schema,
    bool bypassAvailabilityCheck = false,
  }) async {
    final revision = _revision;
    // 専用のシステム指示はNano V3以降で使える。指示はテキストに含める。
    final useSchema = schema != null && _usesNativeSchemas;
    final config = GenerationConfig(
      maxTokens: 512,
      temperature: 0.3,
      responseFormat: useSchema ? ResponseFormat.json : ResponseFormat.text,
      schema: useSchema ? schema : null,
      maxRepairAttempts: 0,
    );
    if (bypassAvailabilityCheck && !_useCustomAi) {
      return _generateBypassingAvailability(revision, prompt, config);
    }
    final session = await _ai.createSession(config: config);
    Future<void> closeSession() => session.close();
    try {
      _checkCurrent(revision);
      _closeActiveSession = closeSession;
      final tokens = await _countTokens(session, prompt);
      _checkCurrent(revision);
      if (tokens > 3400) throw const _OnDeviceInputTooLong();
      final response = await session.ask(prompt);
      _checkCurrent(revision);
      return response.text;
    } finally {
      if (identical(_closeActiveSession, closeSession)) {
        _closeActiveSession = null;
      }
      await _release(closeSession());
    }
  }

  Future<String> _generateBypassingAvailability(
    int revision,
    String prompt,
    GenerationConfig config,
  ) async {
    final platform = FlutterDeviceAiPlatform.instance;
    final sessionId = await platform.createSession(config: config);
    Future<void> closeSession() => platform.sessionClose(sessionId);
    try {
      _checkCurrent(revision);
      _closeActiveSession = closeSession;
      final tokens = await _countTokensWith(
        () => platform.sessionCountTokens(sessionId, text: prompt),
        prompt,
      );
      _checkCurrent(revision);
      if (tokens > 3400) throw const _OnDeviceInputTooLong();
      await platform.sessionAddQuery(sessionId, prompt);
      _checkCurrent(revision);
      final response = await platform.sessionGetResponse(
        sessionId,
        config: config,
      );
      _checkCurrent(revision);
      return response.text;
    } finally {
      if (identical(_closeActiveSession, closeSession)) {
        _closeActiveSession = null;
      }
      await _release(closeSession());
    }
  }

  static int _estimateTokens(String prompt) =>
      (prompt.runes.length * 1.2).ceil();

  Future<int> _countTokens(OnDeviceAiSession session, String prompt) =>
      _countTokensWith(() => session.countTokens(text: prompt), prompt);

  Future<int> _countTokensWith(
    Future<int> Function() count,
    String prompt,
  ) async {
    final estimated = _estimateTokens(prompt);
    final pending = count();
    try {
      final nativeCount = await pending.timeout(countTimeout);
      if (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS) {
        return nativeCount > estimated ? nativeCount : estimated;
      }
      return nativeCount;
    } on OnDeviceAiException {
      return estimated;
    } on TimeoutException {
      // 計測が終わる前に生成を始めない。タイムアウト後も計測自体は待つ。
      try {
        await pending;
      } catch (_) {}
      return estimated;
    }
  }

  void cancelPending() {
    _revision++;
    final download = _download;
    final closeSession = _closeActiveSession;
    _download = null;
    _closeActiveSession = null;
    if (download != null) unawaited(_release(download.cancel()));
    if (closeSession != null) unawaited(_release(closeSession()));
  }

  Future<void> _release(Future<void> operation) async {
    try {
      await operation;
    } catch (_) {
      // ネイティブ側の切断後も処理の取り消しは維持する。
    }
  }
}

class OnDeviceException implements Exception {
  final String message;
  const OnDeviceException(this.message);

  @override
  String toString() => message;
}

class _OnDeviceInputTooLong implements Exception {
  const _OnDeviceInputTooLong();
}

/// 端末AIの状態機械（ホリホリの OnDeviceBackend の骨格を移植し、
/// 生成メソッドだけカオスの「タスク整理」に差し替えたもの）。
///
/// 状態キャッシュは SharedPreferences に持つ（ホリホリではコールバック
/// 注入だったが、カオスでは利用側が1つだけなので内部実装にした）。
class OnDeviceBackend {
  late final OnDeviceTextClient _client;
  final Duration statusTimeout;
  final Duration downloadTimeout;
  final Duration generateTimeout;

  /// 生成が [OnDeviceAiGenerationException] で失敗したときの再試行までの待機。
  /// AICore は初回呼び出しの初期化で失敗し、少し置くと通ることがある。
  final Duration generationRetryDelay;

  /// モデルのダウンロード進捗（0.0〜1.0、不確定・終了時は null）。
  /// 設定画面の「モデルを準備」が購読する。
  final ValueNotifier<double?> downloadProgress =
      ValueNotifier<double?>(null);

  int _revision = 0;
  SharedPreferences? _prefs;

  String? lastError;

  /// 最後に発生したネイティブ生成エラーの詳細（コード＋メッセージ）。
  ///
  /// ユーザー向け文面（[lastError]）にはネイティブ例外の生メッセージを
  /// 出さない代わりに、ここへ保全し、設定の「AIの診断」で理由を追える
  /// ようにする。再試行で回復した一時的な失敗も記録する。
  /// 生成系の呼び出しごとにリセットされる。
  String? lastGenerationErrorDetail;
  OnDeviceStatus? lastStatus;

  /// 最後に得た状態確認の結果（メッセージ込み）。診断表示用。
  OnDeviceCheck? lastCheck;
  OnDeviceLifecycle lifecycle = OnDeviceLifecycle.idle;

  static const _statusCacheKey = 'chaos_todo_ai_status_v1';

  OnDeviceBackend({
    OnDeviceTextClient? client,
    this.statusTimeout = const Duration(seconds: 6),
    this.downloadTimeout = const Duration(seconds: 120),
    this.generateTimeout = const Duration(seconds: 18),
    this.generationRetryDelay = const Duration(seconds: 1),
  }) {
    // 既定クライアントのDL進捗は downloadProgress へ流す
    // （設定画面の「モデルを準備」が購読する）。
    _client = client ??
        FlutterOnDeviceClient(
          onDownloadProgress: (v) => downloadProgress.value = v,
        );
  }

  // ------------------------------------------------------------------
  // 状態キャッシュ（SharedPreferences）
  // ------------------------------------------------------------------

  Future<void> _ensurePrefs() async {
    _prefs ??= await SharedPreferences.getInstance();
  }

  OnDeviceCheck? _readCachedStatus() {
    try {
      final raw = _prefs?.getString(_statusCacheKey);
      if (raw == null || raw.isEmpty) return null;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final name = j['status'] as String?;
      final status = OnDeviceStatus.values
          .where((s) => s.name == name)
          .firstOrNull;
      if (status == null) return null;
      return OnDeviceCheck(status, j['message'] as String? ?? '');
    } catch (_) {
      return null;
    }
  }

  void _writeCachedStatus(OnDeviceCheck check) {
    _prefs?.setString(
      _statusCacheKey,
      jsonEncode({'status': check.status.name, 'message': check.message}),
    );
  }

  void _clearCachedStatus() {
    _prefs?.remove(_statusCacheKey);
  }

  // ------------------------------------------------------------------
  // 内部ユーティリティ
  // ------------------------------------------------------------------

  void _checkCurrent(int revision) {
    if (revision != _revision) throw const AiCancelled();
  }

  void _cancelClient() {
    final client = _client;
    if (client is FlutterOnDeviceClient) client.cancelPending();
  }

  String _describeAiError(Object error, {required String fallback}) {
    if (error is OnDeviceAiUnavailableException) {
      return '$onDeviceModelNameは現在利用できません。';
    }
    if (error is OnDeviceAiUnsupportedException) {
      return 'この端末では$onDeviceModelNameを利用できません。';
    }
    if (error is OnDeviceAiSessionBusyException) {
      return '$onDeviceModelNameが別の処理を実行中です。少し待ってからもう一度お試しください。';
    }
    if (error is OnDeviceAiCancelledException) {
      return '$onDeviceModelNameの処理を中断しました。';
    }
    if (error is OnDeviceAiGenerationException ||
        error is OnDeviceAiStructuredOutputException ||
        error is OnDeviceAiSchemaException) {
      return '$onDeviceModelNameから応答を取得できませんでした。';
    }
    return fallback;
  }

  /// ネイティブ例外の詳細を診断用に整形する（長すぎる場合は切り詰める）。
  static String _nativeErrorDetail(Object error) {
    final raw = error is OnDeviceAiException
        ? '${error.code}: ${error.message}'
        : '$error';
    final trimmed = raw.trim();
    return trimmed.length <= 300 ? trimmed : '${trimmed.substring(0, 300)}…';
  }

  /// ネイティブ例外の理由を [lastGenerationErrorDetail] へ保全する。
  /// ユーザー向け文面には出さないが、診断で理由を追えるようにするため。
  void _recordGenerationError(Object error) {
    if (error is OnDeviceAiException) {
      lastGenerationErrorDetail = _nativeErrorDetail(error);
    }
  }

  // ------------------------------------------------------------------
  // 準備（状態確認＋必要ならDL）
  // ------------------------------------------------------------------

  Future<void> _prepare(
    int revision, {
    required bool allowDownload,
    bool probeOnCheckFailed = false,
  }) async {
    await _ensurePrefs();
    lifecycle = OnDeviceLifecycle.checking;
    final OnDeviceCheck check;
    final cached = allowDownload ? null : _readCachedStatus();
    if (cached != null &&
        (cached.status == OnDeviceStatus.unavailable ||
            cached.status == OnDeviceStatus.needsDownload)) {
      check = cached;
    } else {
      try {
        check = await _client.checkStatus().timeout(statusTimeout);
      } catch (_) {
        if (revision == _revision) _clearCachedStatus();
        rethrow;
      }
      _checkCurrent(revision);
      _writeCachedStatus(check);
    }
    lastStatus = check.status;
    lastCheck = check;
    switch (check.status) {
      case OnDeviceStatus.available:
        break;
      case OnDeviceStatus.needsDownload:
        lifecycle = OnDeviceLifecycle.downloadable;
        if (!allowDownload) {
          throw const OnDeviceException('設定で端末AIのモデルを準備してください。');
        }
        lifecycle = OnDeviceLifecycle.downloading;
        await _client.downloadModel().timeout(downloadTimeout);
        _checkCurrent(revision);
        lastStatus = OnDeviceStatus.available;
        lastCheck = const OnDeviceCheck(OnDeviceStatus.available);
        _writeCachedStatus(const OnDeviceCheck(OnDeviceStatus.available));
      case OnDeviceStatus.checkFailed:
        // 状態確認（ML Kit の checkStatus）だけが失敗し、生成そのものは
        // 通る端末がある（Pixel 10 Pro で実測: checkStatus が
        // 「Could not query AICore: null」を返す一方、別パッケージの
        // 検証版では生成が成功した。ホリホリ docs/ONDEVICE_POC.md 参照）。
        // プラグインの生成経路は availability() を挟まないプラットフォーム層で
        // 実際に生成を1回試して結果で判定する（probe）。
        if (!probeOnCheckFailed) {
          lifecycle = OnDeviceLifecycle.unavailable;
          throw OnDeviceException(
            '$onDeviceServiceNameの状態を確認できませんでした。'
            '状態が取れなくても生成できる場合があるため、'
            '設定の「生成を試す」ボタンで実際に生成できるか確認してください。'
            '${check.message.isEmpty ? '' : '（${check.message}）'}',
          );
        }
        break;
      case OnDeviceStatus.unavailable:
        lifecycle = OnDeviceLifecycle.unavailable;
        throw OnDeviceException(
          check.message.isEmpty ? '端末AIは現在利用できません。' : check.message,
        );
    }
    lifecycle = OnDeviceLifecycle.ready;
  }

  /// 状態確認だけを行う（設定画面の「状態を確認」用）。
  Future<OnDeviceCheck> diagnose() async {
    await _ensurePrefs();
    try {
      final result = await _client.checkStatus().timeout(statusTimeout);
      lastStatus = result.status;
      lastCheck = result;
      _writeCachedStatus(result);
      return result;
    } on TimeoutException {
      lastStatus = OnDeviceStatus.checkFailed;
      lastCheck = OnDeviceCheck(
        OnDeviceStatus.checkFailed,
        '$onDeviceServiceNameから時間内に応答がありませんでした。',
      );
      _clearCachedStatus();
      return lastCheck!;
    } catch (_) {
      lastStatus = OnDeviceStatus.checkFailed;
      lastCheck = OnDeviceCheck(
        OnDeviceStatus.checkFailed,
        '$onDeviceServiceNameの状態を確認できませんでした。',
      );
      _clearCachedStatus();
      return lastCheck!;
    }
  }

  /// 生成テストを伴わない単独のモデル準備（設定画面の「モデルを準備」用）。
  Future<OnDeviceCheck> prepareModel() async {
    final revision = ++_revision;
    _cancelClient();
    lastError = null;
    try {
      await _prepare(revision, allowDownload: true);
      return const OnDeviceCheck(OnDeviceStatus.available);
    } on TimeoutException {
      _checkCurrent(revision);
      final phase = lifecycle;
      cancelPending();
      lifecycle = OnDeviceLifecycle.timedOut;
      lastError = switch (phase) {
        OnDeviceLifecycle.checking => '$onDeviceServiceNameから時間内に応答がありませんでした。',
        OnDeviceLifecycle.downloading => '時間内にモデルを取得できませんでした。',
        _ => '端末AIから時間内に応答がありませんでした。',
      };
      throw OnDeviceException(lastError!);
    } on AiCancelled {
      rethrow;
    } catch (error) {
      _checkCurrent(revision);
      final failure = error is OnDeviceException
          ? error
          : OnDeviceException(
              _describeAiError(error, fallback: '端末AIの準備に失敗しました。'),
            );
      lastError = failure.message;
      throw failure;
    }
  }

  void cancelPending() {
    _revision++;
    lifecycle = OnDeviceLifecycle.cancelled;
    _cancelClient();
  }

  // ------------------------------------------------------------------
  // 生成（状態機械＋リトライ）
  // ------------------------------------------------------------------

  /// プロンプト生成とパースを注入して、端末AI生成を1回分実行する
  /// （ホリホリの _generateParsed に相当する骨格）。
  ///
  /// - 状態が needsDownload なら例外（通常フローではDLしない）。
  /// - 状態確認が checkFailed なら、availability を挟まない probe 経路で
  ///   実際に生成を試し、成功したら状態を available に昇格させる。
  /// - パースが null を返したら最大2周まで再生成する。
  /// - 生成例外（AICore初回初期化失敗が多い）は1秒置いて全体で1回だけ再試行。
  /// - 全体の上限は [generateTimeout]。
  /// 失敗はすべて [OnDeviceException]（またはキャンセル時は [AiCancelled]）
  /// にして投げる。呼び出し側は受けてルールベースへ倒す。
  Future<T> runGeneration<T>(
    String Function(int budget) prompt,
    T? Function(String text, int budget) parse, {
    Map<String, Object> Function(int budget)? schema,
  }) async {
    final revision = ++_revision;
    _cancelClient();
    lastError = null;
    lastGenerationErrorDetail = null;
    try {
      await _prepare(
        revision,
        allowDownload: false,
        probeOnCheckFailed: true,
      );
      final value = await _tryOutput(
        revision,
        prompt,
        parse,
        schema,
        bypassAvailabilityCheck: lastStatus == OnDeviceStatus.checkFailed,
      ).timeout(generateTimeout);
      if (lastStatus == OnDeviceStatus.checkFailed) {
        // 状態確認は失敗したが生成は通った。生成の成功が事実として
        // 確定なので、状態は「利用可」に昇格させてキャッシュする。
        lastStatus = OnDeviceStatus.available;
        lastCheck = const OnDeviceCheck(OnDeviceStatus.available);
        _writeCachedStatus(const OnDeviceCheck(OnDeviceStatus.available));
      }
      return value;
    } on TimeoutException {
      _checkCurrent(revision);
      final phase = lifecycle;
      cancelPending();
      lifecycle = OnDeviceLifecycle.timedOut;
      lastError = switch (phase) {
        OnDeviceLifecycle.checking => '$onDeviceServiceNameから時間内に応答がありませんでした。',
        OnDeviceLifecycle.downloading => '時間内にモデルを取得できませんでした。',
        _ => '$onDeviceModelNameから時間内に応答がありませんでした。',
      };
      throw OnDeviceException(lastError!);
    } on AiCancelled {
      rethrow;
    } catch (error) {
      _checkCurrent(revision);
      _recordGenerationError(error);
      final failure = error is OnDeviceException
          ? error
          : OnDeviceException(
              _describeAiError(
                error,
                fallback: '$onDeviceModelNameの処理に失敗しました。',
              ),
            );
      lastError = failure.message;
      throw failure;
    }
  }

  Future<T> _tryOutput<T>(
    int revision,
    String Function(int budget) prompt,
    T? Function(String text, int budget) parse,
    Map<String, Object> Function(int budget)? schema, {
    bool bypassAvailabilityCheck = false,
  }) async {
    var budget = kAiFullBudget;
    var inputTooLong = false;
    var generationRetried = false;
    // 試行回数の上限: パース再試行込みで最大2周＋生成エラーの再試行1回
    // ＝生成呼び出しは最大3回まで。再試行はパース再試行の枠を消費しない。
    for (var attempt = 0; attempt < 2; attempt++) {
      _checkCurrent(revision);
      inputTooLong = false;
      try {
        final client = _client;
        final input = prompt(budget);
        final text = client is FlutterOnDeviceClient
            ? await client.generate(
                input,
                schema: schema?.call(budget),
                bypassAvailabilityCheck: bypassAvailabilityCheck,
              )
            : await client.generate(input);
        _checkCurrent(revision);
        final value = parse(text, budget);
        if (value != null) return value;
      } on _OnDeviceInputTooLong {
        inputTooLong = true;
        budget = kAiCompactBudget;
      } on OnDeviceAiStructuredOutputException {
        // SDKの補修を使わず、既存の生成回数上限でやり直す。
      } on OnDeviceAiGenerationException catch (error) {
        // AICore の初回初期化失敗は、短い待機を挟んだ再試行で通ることが
        // 知られている。理由は診断用に保全してから、全体で1回だけ
        // 再試行する（2回目の失敗はそのまま伝播させ、次候補へ落とす）。
        _recordGenerationError(error);
        if (generationRetried) rethrow;
        generationRetried = true;
        await Future<void>.delayed(generationRetryDelay);
        _checkCurrent(revision);
        attempt--;
      }
    }
    if (inputTooLong) {
      throw OnDeviceException('入力が長すぎるため$onDeviceModelNameで処理できませんでした。');
    }
    throw OnDeviceException('$onDeviceModelNameから使える形式の応答が返りませんでした。');
  }
}
