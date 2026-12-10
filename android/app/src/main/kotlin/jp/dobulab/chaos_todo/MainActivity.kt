package jp.dobulab.chaos_todo

import android.app.Activity
import android.content.Intent
import android.speech.RecognizerIntent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "jp.dobulab.chaos_todo/native"
    private var channel: MethodChannel? = null
    private var pendingVoiceResult: MethodChannel.Result? = null

    // 端末AI（Gemini Nano / Apple Intelligence）は v0.6.0 から
    // flutter_device_ai プラグイン経由（Dart 側 lib/on_device_backend.dart）。
    // 自前チャンネル（jp.dobulab.chaos_todo/ai）は廃止した。

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                // 起動時の共有インテント（ACTION_SEND text/plain）の本文を返す。
                "getInitialSharedText" -> result.success(extractSharedText(intent))
                // 音声認識を開始する。結果は文字列で返し、Dart側が入力欄へ入れる
                // （自動保存はしない。本人がEnterで確定する）。
                "startVoiceInput" -> startVoiceInput(result)
                else -> result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val text = extractSharedText(intent)
        if (text != null) {
            channel?.invokeMethod("onSharedText", text)
        }
        // ウィジェットからの起動では、既に開いているアプリでも
        // Dart側に「①入れるを開く」合図を送る。
        if (intent.getBooleanExtra(EXTRA_OPEN_CAPTURE, false)) {
            channel?.invokeMethod("onOpenCapture", null)
        }
    }

    private fun extractSharedText(intent: Intent?): String? {
        if (intent == null) return null
        if (intent.action != Intent.ACTION_SEND) return null
        if (intent.type != "text/plain") return null
        val text = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()
        return if (text.isNullOrEmpty()) null else text
    }

    private fun startVoiceInput(result: MethodChannel.Result) {
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM
            )
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, "ja-JP")
            putExtra(RecognizerIntent.EXTRA_PROMPT, "話してください")
        }
        if (intent.resolveActivity(packageManager) == null) {
            result.error("unavailable", "この端末では音声入力が使えません", null)
            return
        }
        pendingVoiceResult = result
        @Suppress("DEPRECATION")
        startActivityForResult(intent, REQUEST_VOICE)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQUEST_VOICE) return
        val pending = pendingVoiceResult ?: return
        pendingVoiceResult = null
        if (resultCode == Activity.RESULT_OK && data != null) {
            val results = data.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
            pending.success(results?.firstOrNull() ?: "")
        } else {
            // キャンセルはエラーにせず空文字で返す（Dart側は何もしない）。
            pending.success("")
        }
    }

    companion object {
        private const val REQUEST_VOICE = 1001

        /** ウィジェットのタップで「①入れる」を開く合図の extra キー。 */
        const val EXTRA_OPEN_CAPTURE = "jp.dobulab.chaos_todo.OPEN_CAPTURE"
    }
}
