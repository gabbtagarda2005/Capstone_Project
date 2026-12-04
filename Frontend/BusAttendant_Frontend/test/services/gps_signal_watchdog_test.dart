import 'package:flutter_test/flutter_test.dart';
import 'package:bus_attendant_app/services/gps_signal_watchdog.dart';

void main() {
  group('GpsSignalWatchdog', () {
    final t0 = DateTime(2026, 1, 1, 8, 0, 0);
    const staleTimeout = Duration(milliseconds: 10000);

    test('mirrors the backend PHONE_GPS_TIMEOUT_MS default (10000ms)', () {
      expect(GpsSignalWatchdog.defaultStaleTimeout, const Duration(milliseconds: 10000));
    });

    test('is "initializing" before the grace window elapses with no fix yet', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      expect(w.statusAt(t0.add(const Duration(seconds: 5))), GpsSignalStatus.initializing);
    });

    test('a valid fix establishes a healthy state', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      final accepted = w.recordFix(t0, latitude: 8.1477, longitude: 125.1324);
      expect(accepted, isTrue);
      expect(w.statusAt(t0.add(const Duration(seconds: 2))), GpsSignalStatus.healthy);
    });

    test('no fix ever received triggers "stale" once the timeout elapses', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      expect(w.statusAt(t0.add(const Duration(seconds: 11))), GpsSignalStatus.stale);
    });

    test('a fix older than the stale timeout triggers "stale"', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      w.recordFix(t0, latitude: 8.1477, longitude: 125.1324);
      expect(w.statusAt(t0.add(const Duration(seconds: 9))), GpsSignalStatus.healthy);
      expect(w.statusAt(t0.add(const Duration(seconds: 10))), GpsSignalStatus.stale);
    });

    test('GPS service disabled overrides everything else', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      w.recordFix(t0, latitude: 8.1477, longitude: 125.1324);
      w.updateServiceEnabled(false);
      expect(w.statusAt(t0.add(const Duration(seconds: 1))), GpsSignalStatus.serviceDisabled);
    });

    test('permission denied overrides a recent valid fix', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      w.recordFix(t0, latitude: 8.1477, longitude: 125.1324);
      w.updatePermissionGranted(false);
      expect(w.statusAt(t0.add(const Duration(seconds: 1))), GpsSignalStatus.permissionDenied);
    });

    test('a new valid fix clears a prior stale status back to healthy', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      expect(w.statusAt(t0.add(const Duration(seconds: 11))), GpsSignalStatus.stale);
      final t1 = t0.add(const Duration(seconds: 12));
      final accepted = w.recordFix(t1, latitude: 8.15, longitude: 125.13);
      expect(accepted, isTrue);
      expect(w.statusAt(t1.add(const Duration(seconds: 1))), GpsSignalStatus.healthy);
    });

    test('(0,0) is rejected and does not restore a healthy status', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      expect(w.statusAt(t0.add(const Duration(seconds: 11))), GpsSignalStatus.stale);
      final accepted = w.recordFix(t0.add(const Duration(seconds: 12)), latitude: 0, longitude: 0);
      expect(accepted, isFalse);
      expect(w.lastValidFixAt, isNull);
      expect(w.statusAt(t0.add(const Duration(seconds: 13))), GpsSignalStatus.stale);
    });

    test('out-of-range coordinates are rejected', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      expect(w.recordFix(t0, latitude: 95, longitude: 125), isFalse);
      expect(w.recordFix(t0, latitude: 8, longitude: -200), isFalse);
      expect(w.lastValidFixAt, isNull);
    });

    test('reset() clears fix history and restarts the grace window', () {
      final w = GpsSignalWatchdog(staleTimeout: staleTimeout);
      w.start(t0);
      w.recordFix(t0, latitude: 8.15, longitude: 125.13);
      w.reset();
      expect(w.lastValidFixAt, isNull);
      expect(w.watchStartedAt, isNull);
      final t1 = t0.add(const Duration(minutes: 5));
      w.start(t1);
      expect(w.statusAt(t1.add(const Duration(seconds: 1))), GpsSignalStatus.initializing);
    });

    test('messageFor returns null for healthy/initializing, text otherwise', () {
      expect(GpsSignalWatchdog.messageFor(GpsSignalStatus.healthy), isNull);
      expect(GpsSignalWatchdog.messageFor(GpsSignalStatus.initializing), isNull);
      expect(GpsSignalWatchdog.messageFor(GpsSignalStatus.serviceDisabled), isNotNull);
      expect(GpsSignalWatchdog.messageFor(GpsSignalStatus.permissionDenied), isNotNull);
      expect(GpsSignalWatchdog.messageFor(GpsSignalStatus.stale, staleSeconds: 15), contains('15s'));
    });
  });
}
