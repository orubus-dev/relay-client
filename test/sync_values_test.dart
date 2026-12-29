import 'package:flutter_test/flutter_test.dart';
import 'package:relay_client/data/local/sync_values.dart';

void main() {
  test('sync orders timestamps by instant, including offsets and fractions', () {
    final cursor = syncInstant('2026-01-01T12:00:00Z')!;
    expect(syncInstant('2026-01-01T12:00:00.5Z')!.isAfter(cursor), isTrue);
    expect(syncInstant('2026-01-01T13:00:00+01:00'), cursor);
    expect(syncInstant('2026-01-01T13:30:00+02:00')!.isBefore(cursor), isTrue);
  });

  test('malformed optional fields cannot throw or advance the sync cursor', () {
    expect(syncText(['bad']), isNull);
    expect(syncText('photo.jpg'), 'photo.jpg');
    expect(syncInstant('invalid'), isNull);
    expect(syncInstant(null), isNull);
  });
}
