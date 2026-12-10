/// カオスtodo のデータモデル（SPEC v1: 1件＝これだけ）。
class TodoItem {
  TodoItem({
    required this.id,
    required this.text,
    required this.createdAt,
    this.date,
    this.done = false,
    this.doneDate,
    this.todayFlag = false,
  });

  /// 一意の識別子。
  final String id;

  /// 本文（1行のテキスト、入力そのまま）。
  final String text;

  /// 作成日時（並びは入れた順で固定）。
  final DateTime createdAt;

  /// 日付の言葉から判定した日付（時刻なし）。なければ null ＝受け箱に残る。
  final DateTime? date;

  /// 完了したか。
  final bool done;

  /// 完了した日（時刻なし）。完了した行はこの日の間だけ今日画面に残る。
  final DateTime? doneDate;

  /// 流し見で「今日やる」にしたもの（日付がなくても今日に出る）。
  final bool todayFlag;

  TodoItem copyWith({
    String? text,
    DateTime? date,
    bool clearDate = false,
    bool? done,
    DateTime? doneDate,
    bool clearDoneDate = false,
    bool? todayFlag,
  }) {
    return TodoItem(
      id: id,
      text: text ?? this.text,
      createdAt: createdAt,
      date: clearDate ? null : (date ?? this.date),
      done: done ?? this.done,
      doneDate: clearDoneDate ? null : (doneDate ?? this.doneDate),
      todayFlag: todayFlag ?? this.todayFlag,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'text': text,
        'createdAt': createdAt.toIso8601String(),
        'date': date?.toIso8601String(),
        'done': done,
        'doneDate': doneDate?.toIso8601String(),
        'todayFlag': todayFlag,
      };

  factory TodoItem.fromJson(Map<String, dynamic> json) {
    DateTime? parseDate(dynamic v) =>
        v == null ? null : DateTime.parse(v as String);
    return TodoItem(
      id: json['id'] as String,
      text: json['text'] as String,
      createdAt: DateTime.parse(json['createdAt'] as String),
      date: parseDate(json['date']),
      done: json['done'] as bool? ?? false,
      doneDate: parseDate(json['doneDate']),
      todayFlag: json['todayFlag'] as bool? ?? false,
    );
  }
}

/// 時刻を落として日付だけにする。
DateTime dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// 同じ日かどうか（時刻は見ない）。
bool isSameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

/// a の日付が b の日付より前か（時刻は見ない）。
bool isBeforeDay(DateTime a, DateTime b) {
  final da = dateOnly(a);
  final db = dateOnly(b);
  return da.isBefore(db);
}
