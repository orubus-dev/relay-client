/// Validate server values before using them in a database row or cursor.
String? syncText(Object? value) => value is String ? value : null;

DateTime? syncInstant(Object? value) =>
    value is String ? DateTime.tryParse(value)?.toUtc() : null;
