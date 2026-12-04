/// Decides whether the attendant should see a GPS-lost warning. Pure Dart (no Flutter/Geolocator
/// dependency) so it can be unit-tested directly — [main_shell.dart] owns the actual Geolocator
/// calls and timers and just reports their outcomes in here.
enum GpsSignalStatus {
  /// No valid fix yet, but still within the startup grace window — don't warn.
  initializing,

  /// A fix has been accepted within [GpsSignalWatchdog.staleTimeout].
  healthy,

  /// `Geolocator.isLocationServiceEnabled()` reports false (GPS turned off).
  serviceDisabled,

  /// Location permission is denied or revoked.
  permissionDenied,

  /// Either no fix has ever arrived (past the startup grace window) or the last accepted fix is
  /// older than [GpsSignalWatchdog.staleTimeout] — both read as "signal lost" to the attendant.
  stale,
}

/// Tracks GPS fix freshness against the same staleness window the backend uses to judge the
/// phone's own GPS source (`PHONE_GPS_TIMEOUT_MS` / `PHONE_GPS_STALE_TIMEOUT_MS` in
/// Backend/Admin_Backend/config/gpsThresholds.js, default 10_000ms). That file must not be edited
/// or imported from here (no public endpoint exposes the live value to a client either), so
/// [defaultStaleTimeout] is a hand-kept mirror of its default — see TC-GT-07's "PHONE_GPS_TIMEOUT_MS"
/// report requirement. If that backend default ever changes, update this constant to match.
class GpsSignalWatchdog {
  GpsSignalWatchdog({this.staleTimeout = defaultStaleTimeout});

  static const Duration defaultStaleTimeout = Duration(milliseconds: 10000);

  final Duration staleTimeout;

  DateTime? _watchStartedAt;
  DateTime? _lastValidFixAt;
  bool _serviceEnabled = true;
  bool _permissionGranted = true;

  DateTime? get watchStartedAt => _watchStartedAt;
  DateTime? get lastValidFixAt => _lastValidFixAt;

  /// Begins (or re-begins, after [reset]) the startup grace window. Idempotent — calling it again
  /// while already watching does not push the grace window back out.
  void start(DateTime now) {
    _watchStartedAt ??= now;
  }

  /// Clears all tracked state — call when a fresh GPS session begins (e.g. going live again after
  /// the overlay-level GPS-lost recovery) so the startup grace window applies again.
  void reset() {
    _watchStartedAt = null;
    _lastValidFixAt = null;
  }

  void updateServiceEnabled(bool enabled) => _serviceEnabled = enabled;

  void updatePermissionGranted(bool granted) => _permissionGranted = granted;

  /// Records a fix. Returns false (and leaves [lastValidFixAt] untouched) for anything that isn't
  /// a real GPS reading — see [isValidFix].
  bool recordFix(DateTime at, {required double latitude, required double longitude}) {
    if (!isValidFix(latitude, longitude)) return false;
    _lastValidFixAt = at;
    return true;
  }

  /// Shared coordinate gate for anything that needs a real GPS fix before acting on it (live
  /// pings here, and SOS/incident submission in main_shell.dart / SosOutboxStore) — rejects
  /// non-finite values, out-of-range lat/lng, and the (0,0) "null island" pair a device can
  /// report before it has an actual fix.
  static bool isValidFix(double latitude, double longitude) {
    if (!latitude.isFinite || !longitude.isFinite) return false;
    if (latitude < -90 || latitude > 90) return false;
    if (longitude < -180 || longitude > 180) return false;
    if (latitude == 0 && longitude == 0) return false;
    return true;
  }

  GpsSignalStatus statusAt(DateTime now) {
    if (!_serviceEnabled) return GpsSignalStatus.serviceDisabled;
    if (!_permissionGranted) return GpsSignalStatus.permissionDenied;
    final lastFix = _lastValidFixAt;
    if (lastFix != null) {
      return now.difference(lastFix) >= staleTimeout ? GpsSignalStatus.stale : GpsSignalStatus.healthy;
    }
    final started = _watchStartedAt;
    if (started == null) return GpsSignalStatus.initializing;
    return now.difference(started) >= staleTimeout ? GpsSignalStatus.stale : GpsSignalStatus.initializing;
  }

  /// Warning text for [status], or null when nothing should be shown. [staleSeconds] adds the
  /// elapsed time to the stale-signal message when available.
  static String? messageFor(GpsSignalStatus status, {int? staleSeconds}) {
    switch (status) {
      case GpsSignalStatus.serviceDisabled:
      case GpsSignalStatus.permissionDenied:
        return "GPS signal lost. Please check your device's location settings.";
      case GpsSignalStatus.stale:
        return staleSeconds != null
            ? 'GPS signal lost — no location update in ${staleSeconds}s. Move to open sky or check your connection.'
            : "GPS signal lost. Please check your device's location settings.";
      case GpsSignalStatus.initializing:
      case GpsSignalStatus.healthy:
        return null;
    }
  }
}
