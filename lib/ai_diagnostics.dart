import 'dart:convert';
import 'dart:io' show Platform;

import 'package:shared_preferences/shared_preferences.dart';

/// 端末AIの「最後の試行」の記録（v0.5.3〜。ROOTCAUSE_AI_v1 参照）。
///
/// これまで、端末AIが使われなかった理由は9種類以上の分岐のどれでも
/// ありうるのに、証拠は logcat にしか残らず、アプリ内では全部同じ
/// 「ルールで並べたよ」に見えていた。過去2回の修正が外れたのは
/// 観測手段が無かったため。ここでは試行の各段階で起きたことを
/// 端末内に永続記録し、設定の「AIの診断」でそのまま読めるようにする。

/// 試行中の作業メモ（1回の整理の間だけ生きる）。
/// OnDeviceAiEngine（v0.6.0〜は flutter_device_ai 経路のバックエンド
/// の状態・詳細を写す）が各段階の事実をここへ書き、GraphStore が
/// 最後に [AiAttemptRecord] へ固めて保存する。
/// nativeStage / nativeErrorCode 等の旧チャンネル由来の欄は、保存済み
/// 記録の読み戻し互換のために残してある（新経路では nativeMessage に
/// バックエンドの lastGenerationErrorDetail が入る）。
class AiAttemptLog {
  AiAttemptLog._();

  static AiAttemptLog? _current;

  /// いま進行中の試行メモ。organizeTasks の外では null。
  static AiAttemptLog? get current => _current;

  static AiAttemptLog begin() {
    final log = AiAttemptLog._();
    _current = log;
    return log;
  }

  static void end() => _current = null;

  // --- 状態確認 ---
  String? statusRaw;
  String? statusMapped;

  // --- 生成 ---
  bool generateCalled = false;
  int promptChars = 0;

  /// 'text' | 'empty' | 'error' | 'unavailable' | 'cancelled' | 'timeout' | 'missing'
  String? generateKind;
  String? nativeStage;
  int? nativeErrorCode;
  int? nativeAiCoreErrorCode;
  String? nativeMessage;
  String? nativeStatusRaw;

  // --- ダウンロード ---
  final List<String> downloadEvents = [];

  // --- 返答と読み取り ---
  int? rawLength;
  String? rawHead;
  String? parseOutcome;
  int parseEntriesSeen = 0;
  int parseEntriesDropped = 0;
  bool retried = false;
  String? retryParseOutcome;

  void noteDownloadEvent(String event) {
    if (downloadEvents.isEmpty || downloadEvents.last != event) {
      downloadEvents.add(event);
    }
  }

  void noteRaw(String raw) {
    rawLength = raw.length;
    rawHead = raw.length <= 200 ? raw : raw.substring(0, 200);
  }
}

/// 永続化される試行記録（最後の1件だけを持つ）。
class AiAttemptRecord {
  AiAttemptRecord({
    required this.at,
    required this.platform,
    required this.selectedCount,
    required this.targetCount,
    this.statusRaw,
    this.statusMapped,
    this.generateCalled = false,
    this.generateKind,
    this.nativeStage,
    this.nativeErrorCode,
    this.nativeAiCoreErrorCode,
    this.nativeMessage,
    this.nativeStatusRaw,
    this.downloadEvents = const [],
    this.rawLength,
    this.rawHead,
    this.parseOutcome,
    this.parseEntriesSeen = 0,
    this.parseEntriesDropped = 0,
    this.retried = false,
    this.retryParseOutcome,
    this.keptPlacements,
    this.droppedPlacements,
    this.goalProposalKept,
    required this.finalSource,
    required this.fallbackReason,
  });

  final DateTime at;

  /// 'android' / 'ios' など（Platform.operatingSystem）。
  final String platform;

  /// 整理ボタンで選ばれていた件数と、実際に提案対象になった件数。
  final int selectedCount;
  final int targetCount;

  final String? statusRaw;
  final String? statusMapped;
  final bool generateCalled;

  /// 生成の帰結（AiAttemptLog.generateKind と同じ語彙）。
  final String? generateKind;
  final String? nativeStage;
  final int? nativeErrorCode;
  final int? nativeAiCoreErrorCode;
  final String? nativeMessage;
  final String? nativeStatusRaw;
  final List<String> downloadEvents;
  final int? rawLength;
  final String? rawHead;

  /// 'ok' | 'salvaged' | 'no-json' | 'decode-failed' | 'empty'
  final String? parseOutcome;
  final int parseEntriesSeen;
  final int parseEntriesDropped;
  final bool retried;
  final String? retryParseOutcome;

  /// 検証（validateOutput）で残った／落とした配置案の件数。
  final int? keptPlacements;
  final int? droppedPlacements;
  final bool? goalProposalKept;

  /// 'ai' | 'rule' | 'none'（生成自体しなかった）。
  final String finalSource;

  /// ルールになった理由（普通の言葉で。そのまま診断に出す）。
  final String fallbackReason;

  static String get platformName {
    try {
      return Platform.operatingSystem;
    } catch (_) {
      return 'unknown';
    }
  }

  Map<String, dynamic> toJson() => {
        'at': at.toIso8601String(),
        'platform': platform,
        'selectedCount': selectedCount,
        'targetCount': targetCount,
        'statusRaw': statusRaw,
        'statusMapped': statusMapped,
        'generateCalled': generateCalled,
        'generateKind': generateKind,
        'nativeStage': nativeStage,
        'nativeErrorCode': nativeErrorCode,
        'nativeAiCoreErrorCode': nativeAiCoreErrorCode,
        'nativeMessage': nativeMessage,
        'nativeStatusRaw': nativeStatusRaw,
        'downloadEvents': downloadEvents,
        'rawLength': rawLength,
        'rawHead': rawHead,
        'parseOutcome': parseOutcome,
        'parseEntriesSeen': parseEntriesSeen,
        'parseEntriesDropped': parseEntriesDropped,
        'retried': retried,
        'retryParseOutcome': retryParseOutcome,
        'keptPlacements': keptPlacements,
        'droppedPlacements': droppedPlacements,
        'goalProposalKept': goalProposalKept,
        'finalSource': finalSource,
        'fallbackReason': fallbackReason,
      };

  factory AiAttemptRecord.fromJson(Map<String, dynamic> j) {
    List<String> strs(dynamic v) =>
        v is List ? [for (final e in v) if (e is String) e] : const [];
    int? intOrNull(dynamic v) => v is num ? v.toInt() : null;
    return AiAttemptRecord(
      at: DateTime.parse(j['at'] as String),
      platform: j['platform'] as String? ?? 'unknown',
      selectedCount: (j['selectedCount'] as num?)?.toInt() ?? 0,
      targetCount: (j['targetCount'] as num?)?.toInt() ?? 0,
      statusRaw: j['statusRaw'] as String?,
      statusMapped: j['statusMapped'] as String?,
      generateCalled: j['generateCalled'] as bool? ?? false,
      generateKind: j['generateKind'] as String?,
      nativeStage: j['nativeStage'] as String?,
      nativeErrorCode: intOrNull(j['nativeErrorCode']),
      nativeAiCoreErrorCode: intOrNull(j['nativeAiCoreErrorCode']),
      nativeMessage: j['nativeMessage'] as String?,
      nativeStatusRaw: j['nativeStatusRaw'] as String?,
      downloadEvents: strs(j['downloadEvents']),
      rawLength: intOrNull(j['rawLength']),
      rawHead: j['rawHead'] as String?,
      parseOutcome: j['parseOutcome'] as String?,
      parseEntriesSeen: (j['parseEntriesSeen'] as num?)?.toInt() ?? 0,
      parseEntriesDropped: (j['parseEntriesDropped'] as num?)?.toInt() ?? 0,
      retried: j['retried'] as bool? ?? false,
      retryParseOutcome: j['retryParseOutcome'] as String?,
      keptPlacements: intOrNull(j['keptPlacements']),
      droppedPlacements: intOrNull(j['droppedPlacements']),
      goalProposalKept: j['goalProposalKept'] as bool?,
      finalSource: j['finalSource'] as String? ?? 'rule',
      fallbackReason: j['fallbackReason'] as String? ?? '',
    );
  }

  /// 診断表示用の平易な要約（複数行テキスト）。
  String summaryText() {
    final lines = <String>[];
    lines.add('日時: ${at.month}月${at.day}日 '
        '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}'
        '（$platform）');
    lines.add('選んだタスク: $selectedCount件 / 対象になった: $targetCount件');
    if (statusRaw != null || statusMapped != null) {
      lines.add('状態確認: ${statusRaw ?? '（不明）'}');
    }
    if (nativeStatusRaw != null && nativeStatusRaw != statusRaw) {
      lines.add('生成の直前の状態: $nativeStatusRaw');
    }
    if (downloadEvents.isNotEmpty) {
      lines.add('ダウンロード: ${downloadEvents.join(' → ')}');
    }
    if (!generateCalled) {
      lines.add('生成: 試していない');
    } else if (generateKind == 'text') {
      lines.add('生成: 返事が返った');
    } else if (generateKind == 'error') {
      final code = nativeErrorCode;
      lines.add('生成: エラーで止まった'
          '${nativeStage != null ? '（段階: $nativeStage）' : ''}'
          '${code != null ? '（コード: $code）' : ''}');
      if (nativeMessage != null && nativeMessage!.isNotEmpty) {
        lines.add('エラーの中身: $nativeMessage');
      }
    } else if (generateKind != null) {
      lines.add('生成: ${switch (generateKind) {
        'empty' => '返事が空だった',
        'unavailable' => '使えない状態だった',
        'cancelled' => '「やめる」で止めた',
        'timeout' => '時間内に返らなかった',
        'missing' => 'AIの受け口が無かった',
        _ => generateKind!,
      }}');
    }
    if (rawLength != null) {
      lines.add('返事の長さ: $rawLength文字');
    }
    if (rawHead != null && rawHead!.isNotEmpty) {
      lines.add('返事の冒頭: $rawHead');
    }
    if (parseOutcome != null) {
      lines.add('読み取り: ${switch (parseOutcome) {
        'ok' => '読めた',
        'salvaged' => '途中まで読めた（残りは救えた分だけ使った）',
        'no-json' => '読めなかった（JSONが見つからない）',
        'decode-failed' => '読めなかった（途中で崩れている）',
        'empty' => '返事が空だった',
        _ => parseOutcome!,
      }}'
          '${parseEntriesDropped > 0 ? '（崩れた配置案 $parseEntriesDropped件は除いた）' : ''}');
    }
    if (retried) {
      lines.add('簡単な頼み方での再試行: した'
          '${retryParseOutcome != null ? '（読み取り: $retryParseOutcome）' : ''}');
    }
    if (keptPlacements != null) {
      lines.add('並べ方の検証: 残った $keptPlacements件'
          '${(droppedPlacements ?? 0) > 0 ? ' / 落とした $droppedPlacements件' : ''}');
    }
    lines.add('結果: ${switch (finalSource) {
      'ai' => '端末AIで並べた',
      'rule' => 'ルールで並べた',
      _ => '生成しなかった',
    }}');
    lines.add('理由: $fallbackReason');
    return lines.join('\n');
  }
}

/// 最後の試行記録の保存・読み出し（SharedPreferences の専用キー）。
class AiDiagnosticsStore {
  static const storageKey = 'chaos_todo_ai_diag_v1';

  static Future<void> save(AiAttemptRecord record) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(storageKey, jsonEncode(record.toJson()));
    } catch (_) {
      // 診断の保存に失敗しても、本来の操作は止めない。
    }
  }

  static Future<AiAttemptRecord?> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(storageKey);
      if (raw == null || raw.isEmpty) return null;
      return AiAttemptRecord.fromJson(
          jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }
}
