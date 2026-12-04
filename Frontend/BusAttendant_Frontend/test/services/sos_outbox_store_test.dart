import 'package:flutter_test/flutter_test.dart';
import 'package:bus_attendant_app/services/sos_outbox_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SosOutboxStore coordinate validation (TC-SMA-08)', () {
    test('a valid fix is queued', () async {
      final store = SosOutboxStore();
      final accepted = await store.enqueue(
        level: 'emergency',
        note: '',
        latitude: 8.1477,
        longitude: 125.1324,
      );
      expect(accepted, isTrue);
      expect(store.length, 1);
    });

    test('(0,0) is rejected and never queued', () async {
      final store = SosOutboxStore();
      final accepted = await store.enqueue(level: 'emergency', note: '', latitude: 0, longitude: 0);
      expect(accepted, isFalse);
      expect(store.length, 0);
    });

    test('out-of-range coordinates are rejected and never queued', () async {
      final store = SosOutboxStore();
      expect(await store.enqueue(level: 'emergency', note: '', latitude: 95, longitude: 125), isFalse);
      expect(await store.enqueue(level: 'emergency', note: '', latitude: 8, longitude: -200), isFalse);
      expect(store.length, 0);
    });
  });
}
