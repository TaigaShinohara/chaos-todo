import 'package:flutter/services.dart';

/// 音声入力の結果。
enum VoiceOutcomeKind { text, cancelled, unavailable }

class VoiceOutcome {
  const VoiceOutcome(this.kind, [this.text = '']);
  final VoiceOutcomeKind kind;
  final String text;
}

/// Android ネイティブとの橋渡し（共有インテント／音声入力）。
/// 取れない環境（iOS・テスト等）では例外を握りつぶして穏やかに失敗する。
///
/// 端末AIは v0.6.0 から flutter_device_ai プラグイン経由になったため、
/// このファイルにAI用のチャンネルはもう無い（lib/on_device_backend.dart
/// 参照。旧チャンネル jp.dobulab.chaos_todo/ai は廃止）。
class NativeBridge {
  static const _channel = MethodChannel('jp.dobulab.chaos_todo/native');

  /// 起動時の共有テキスト（なければ null）。
  static Future<String?> initialSharedText() async {
    try {
      return await _channel.invokeMethod<String>('getInitialSharedText');
    } catch (_) {
      return null;
    }
  }

  static void Function(String text)? _sharedTextHandler;
  static void Function()? _openCaptureHandler;
  static bool _handlerInstalled = false;

  static void _installHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onSharedText':
          if (call.arguments is String) {
            _sharedTextHandler?.call(call.arguments as String);
          }
        case 'onOpenCapture':
          _openCaptureHandler?.call();
      }
      return null;
    });
  }

  /// アプリが開いている間に届いた共有テキストを受け取る。
  static void setSharedTextHandler(void Function(String text) handler) {
    _sharedTextHandler = handler;
    _installHandler();
  }

  /// ホーム画面ウィジェットがタップされた合図を受け取る
  /// （起動済みでも「①入れる」に切り替えるため）。
  static void setOpenCaptureHandler(void Function() handler) {
    _openCaptureHandler = handler;
    _installHandler();
  }

  /// 音声入力を開始する。結果は保存せず、呼び出し側が入力欄へ入れる。
  static Future<VoiceOutcome> startVoiceInput() async {
    try {
      final text = await _channel.invokeMethod<String>('startVoiceInput');
      if (text == null || text.isEmpty) {
        return const VoiceOutcome(VoiceOutcomeKind.cancelled);
      }
      return VoiceOutcome(VoiceOutcomeKind.text, text);
    } on PlatformException catch (e) {
      if (e.code == 'unavailable') {
        return const VoiceOutcome(VoiceOutcomeKind.unavailable);
      }
      return const VoiceOutcome(VoiceOutcomeKind.cancelled);
    } catch (_) {
      return const VoiceOutcome(VoiceOutcomeKind.unavailable);
    }
  }
}
