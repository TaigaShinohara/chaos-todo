import 'models.dart';

/// 日付の言葉の判定（SPEC v1・柱②の唯一の自動処理）。
///
/// 対象はこの範囲に閉じる:
/// - 「今日」→ 当日、「明日」→ 翌日、「明後日」→ 翌々日
/// - 「○月○日」→ その日。過ぎていたら翌年
/// - 「○日」→ その月のその日。過ぎていたら翌月
/// - 「○日間」「○日後」「○日目」は期間・相対表現なので判定しない
/// - 曜日だけの指定は判定しない（null を返す）
/// どれにも当たらなければ null（＝受け箱に残る）。
String? dateWord(String text) {
  final md = RegExp(r'(\d{1,2})月(\d{1,2})日(?![間後目])').firstMatch(text);
  if (md != null) return md.group(0);
  for (final word in ['明後日','明日','今日']) {
    if (text.contains(word)) return word;
  }
  return RegExp(r'(\d{1,2})日(?![間後目])').firstMatch(text)?.group(0);
}

DateTime? parseDateWord(String text, DateTime now) {
  final today = dateOnly(now);

  // ○月○日（直後が 間／後／目 のときは日付として扱わない）
  final md = RegExp(r'(\d{1,2})月(\d{1,2})日(?![間後目])').firstMatch(text);
  if (md != null) {
    final month = int.parse(md.group(1)!);
    final day = int.parse(md.group(2)!);
    final thisYear = DateTime(now.year, month, day);
    if (!_isRealDate(thisYear, month, day)) return null;
    if (thisYear.isBefore(today)) {
      final nextYear = DateTime(now.year + 1, month, day);
      if (!_isRealDate(nextYear, month, day)) return null;
      return nextYear;
    }
    return thisYear;
  }

  if (text.contains('明後日')) return today.add(const Duration(days: 2));
  if (text.contains('明日')) return today.add(const Duration(days: 1));
  if (text.contains('今日')) return today;

  // ○日（「○日間」「○日後」「○日目」は期間・相対表現なので除外）
  final d = RegExp(r'(\d{1,2})日(?![間後目])').firstMatch(text);
  if (d != null) {
    final day = int.parse(d.group(1)!);
    final thisMonth = DateTime(now.year, now.month, day);
    if (!_isRealDate(thisMonth, now.month, day)) return null;
    if (thisMonth.isBefore(today)) {
      final nm = now.month == 12
          ? DateTime(now.year + 1, 1, day)
          : DateTime(now.year, now.month + 1, day);
      if (!_isRealDate(nm, nm.month, day)) return null;
      return nm;
    }
    return thisMonth;
  }

  return null;
}

/// DateTime の繰り上がりで実在しない日付になっていないかを確認する。
bool _isRealDate(DateTime d, int month, int day) =>
    d.month == month && d.day == day;

/// 日付を表示・編集用の「○月○日」表記にする。
String formatDateWord(DateTime d) => '${d.month}月${d.day}日';
