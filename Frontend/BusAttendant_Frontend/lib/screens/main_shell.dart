import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:permission_handler/permission_handler.dart';

import '../services/api_client.dart';
import '../services/app_broadcast_controller.dart';
import '../services/assignment_cache.dart';
import '../services/weather_advisory_controller.dart';
import '../services/google_auth_service.dart';
import '../services/gps_outbox_store.dart';
import '../services/gps_signal_watchdog.dart';
import '../services/live_fleet_socket.dart';
import '../services/network_signal_tier.dart';
import '../services/session_store.dart';
import '../services/sos_outbox_store.dart';
import '../services/ticket_outbox_store.dart';
import '../config/app_branding.dart';
import '../theme/app_colors.dart';
import '../widgets/attendant_inactivity_watcher.dart';
import '../widgets/beacon_lock_handshake.dart';
import '../widgets/gps_visibility_lost_overlay.dart';
import '../widgets/location_access_intro_dialog.dart';
import '../widgets/sos_alert_dialog.dart';
import '../widgets/tactical_notification_panel.dart';
import '../models/ticket_edit_session.dart';
import 'dashboard_page.dart';
import 'login_screen.dart';
import 'passenger_page.dart';
import 'profile_page.dart';
import 'ticketing_page.dart';

/// Web-only: real browser geolocation often fails or is blocked → no pings → admin map empty.
/// Pass both defines to simulate a bus in Bukidnon for stack testing, e.g.
/// `--dart-define=MOCK_GPS_LAT=8.1477 --dart-define=MOCK_GPS_LNG=125.1324`
final double _kMockGpsLat = double.tryParse(
      const String.fromEnvironment('MOCK_GPS_LAT', defaultValue: '')) ??
    0;
final double _kMockGpsLng = double.tryParse(
      const String.fromEnvironment('MOCK_GPS_LNG', defaultValue: '')) ??
    0;

bool _webMockGpsEnabled() =>
    kIsWeb && _kMockGpsLat.abs() > 1e-8 && _kMockGpsLng.abs() > 1e-8;

/// When browser geolocation fails/denied, still post a pin so Admin `/api/buses/live` is not empty (matches default map center).
const double _kWebFallbackLat = 8.1477;
const double _kWebFallbackLng = 125.1324;

class MainShell extends StatefulWidget {
  const MainShell({
    super.key,
    required this.displayName,
    required this.isDarkMode,
    required this.onToggleDarkMode,
  });

  final String displayName;
  final bool isDarkMode;
  final VoidCallback onToggleDarkMode;

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  int _index = 0;
  final _session = SessionStore();
  final _api = ApiClient();
  String? _token;
  String _ticketing = '';
  bool _booting = true;

  ApiBusAssignment? _assignment;
  bool _assignmentReady = false;
  bool _beaconLive = false;
  bool _beaconBusy = false;
  bool _gpsBlocked = false;
  bool _gpsLost = false;
  /// True while one GPS ping (fix + send) is running. The 3s timer skips its tick instead of
  /// stacking a second request — getCurrentPosition alone can take up to 35-45s on a weak fix.
  bool _pingInFlight = false;
  Timer? _pingTimer;
  Timer? _gpsWatchTimer;
  String? _mapSyncError;
  /// Tracks fix freshness / service-enabled / permission state against the same staleness window
  /// the backend uses for the phone's own GPS source (see GpsSignalWatchdog doc comment). A
  /// silently-stale fix (device returns a cached/last-known position with no exception — common
  /// indoors or with a weak lock) never trips the catch-block warning in _pushOnePingOnce, so
  /// _startGpsWatch also polls this independently (see _checkGpsSignalStale).
  final GpsSignalWatchdog _gpsWatchdog = GpsSignalWatchdog();
  LiveFleetSocket? _liveFleet;
  final GpsOutboxStore _gpsOutbox = GpsOutboxStore();
  final TicketOutboxStore _ticketOutbox = TicketOutboxStore();
  final SosOutboxStore _sosOutbox = SosOutboxStore();
  final AssignmentCache _assignmentCache = AssignmentCache();
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  StreamSubscription<Position>? _webGpsSub;
  Position? _lastWebFix;
  /// Web: fixed demo pin if Geolocation API fails or permission denied (still sends telemetry).
  bool _webFallbackGps = false;

  TicketEditSession? _ticketEditBootstrap;
  int _passengerTicketsEpoch = 0;
  AppBroadcastState? _broadcastState;
  Timer? _broadcastPollTimer;
  /// Passenger web “Left something?” — shown in tactical feed (socket `commandAlert` / `lost_item`).
  final List<TacticalNotificationItem> _lostItemAlerts = [];

  /// IDs of notification-feed items already shown to the attendant (opening the bell marks the
  /// current set as seen) — the bell's red dot only lights up for items not in this set, so it
  /// clears on view and only reappears once a genuinely new alert arrives.
  final Set<String> _seenAlertKeys = {};

  bool get _hasUnseenAlerts => _notificationItems().any((n) => !_seenAlertKeys.contains(n.id));

  /// Gates `_onGoLive` until the tactical tracking intro has run (or permission was already granted).
  bool _locationIntroComplete = false;

  /// Admin Settings → Session management (when “Apply policy to Attendant login” is on).
  Timer? _sessionPolicyPollTimer;
  int _sessionTimeoutMinutes = 30;
  bool _sessionPolicyApplyAttendant = true;

  /// Admin portal **Company name** (Settings) via GET /api/staff-profile → `company.name`.
  String _companyTitle = kAppCompanyName;

  LocationSettings _pingLocationSettings({required bool precision}) {
    if (kIsWeb) {
      return WebSettings(
        accuracy: LocationAccuracy.best,
        distanceFilter: 0,
        maximumAge: Duration.zero,
        timeLimit: Duration(seconds: precision ? 60 : 50),
      );
    }
    return LocationSettings(
      accuracy: LocationAccuracy.best,
      distanceFilter: 0,
      timeLimit: Duration(seconds: precision ? 45 : 35),
    );
  }

  void _stopWebGpsStream() {
    _webGpsSub?.cancel();
    _webGpsSub = null;
  }

  void _startWebGpsStream() {
    if (!kIsWeb || _webMockGpsEnabled() || _webFallbackGps) return;
    _stopWebGpsStream();
    _webGpsSub = Geolocator.getPositionStream(
      locationSettings: WebSettings(
        accuracy: LocationAccuracy.best,
        distanceFilter: 0,
        maximumAge: Duration.zero,
        timeLimit: const Duration(minutes: 2),
      ),
    ).listen(
      (Position p) {
        if (!mounted) return;
        setState(() => _lastWebFix = p);
      },
      onError: (_) {},
    );
  }

  Future<void> _activateWebFallbackBeacon({required String snackMessage}) async {
    if (!kIsWeb || !mounted) return;
    _stopWebGpsStream();
    setState(() {
      _webFallbackGps = true;
      _beaconLive = true;
      _gpsBlocked = false;
      _gpsLost = false;
    });
    _startPingLoop();
    _startGpsWatch();
    _startConnectivityWatch();
    await _pushOnePing(precisionHandshake: true);
    if (!mounted) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(snackMessage, style: const TextStyle(fontSize: 13)),
          duration: const Duration(seconds: 12),
          backgroundColor: MintObsidian.mint.withValues(alpha: 0.92),
        ),
      );
    });
  }

  @override
  void initState() {
    super.initState();
    _bindBroadcastFeed();
    _loadToken();
  }

  @override
  void dispose() {
    _pingTimer?.cancel();
    _gpsWatchTimer?.cancel();
    _sessionPolicyPollTimer?.cancel();
    _sessionPolicyPollTimer = null;
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _stopWebGpsStream();
    _liveFleet?.disconnect();
    _liveFleet = null;
    _broadcastPollTimer?.cancel();
    AppBroadcastController.instance.removeListener(_onBroadcastChanged);
    WeatherAdvisoryController.instance.removeListener(_onWeatherAdvisoriesChanged);
    super.dispose();
  }

  void _onBroadcastChanged() {
    if (!mounted) return;
    setState(() {
      _broadcastState = AppBroadcastController.instance.state;
    });
  }

  void _onWeatherAdvisoriesChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _bindBroadcastFeed() {
    final c = AppBroadcastController.instance;
    final w = WeatherAdvisoryController.instance;
    c.removeListener(_onBroadcastChanged);
    c.addListener(_onBroadcastChanged);
    w.removeListener(_onWeatherAdvisoriesChanged);
    w.addListener(_onWeatherAdvisoriesChanged);
    _onBroadcastChanged();
    unawaited(c.poll());
    unawaited(w.poll());
    _broadcastPollTimer?.cancel();
    _broadcastPollTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      unawaited(c.poll());
      unawaited(w.poll());
    });
  }

  List<TacticalNotificationItem> _notificationItems() {
    final items = <TacticalNotificationItem>[..._lostItemAlerts];
    final s = _broadcastState;
    if (s != null && s.visible) {
      TacticalNotifCategory cat;
      if (s.severity == 'critical') {
        cat = TacticalNotifCategory.emergency;
      } else if (s.severity == 'medium') {
        cat = TacticalNotifCategory.schedule;
      } else {
        cat = TacticalNotifCategory.routeSync;
      }
      items.add(
        TacticalNotificationItem(
          id: 'broadcast-${s.message}',
          title: 'Admin broadcast',
          body: s.message,
          at: DateTime.now(),
          category: cat,
        ),
      );
    }
    final wx = WeatherAdvisoryController.instance;
    final wxAt = wx.updatedAt ?? DateTime.now();
    for (final row in wx.rows) {
      items.add(
        TacticalNotificationItem(
          id: 'wx-${row.locationName}',
          title: 'Rain — ${row.locationName}',
          body: '${row.summary} reported at this hub. Reduce speed and watch passengers at stops.',
          at: wxAt,
          category: TacticalNotifCategory.schedule,
        ),
      );
    }
    return items;
  }

  void _onCommandAlert(Map<String, dynamic> data) {
    if (data['kind']?.toString() != 'lost_item') return;
    final id = data['id']?.toString() ?? '';
    if (id.isEmpty) return;
    final busId = data['busId']?.toString().trim() ?? '';
    final mine = (_assignment?.bus?.busId ?? '').trim();
    final unknown = busId.isEmpty || busId == 'UNKNOWN';
    if (!unknown && mine.isNotEmpty && busId != mine) return;

    final email = data['passengerEmail']?.toString().trim() ?? '';
    final fullMessage = data['fullMessage']?.toString().trim();
    final staffLine = data['staffLine']?.toString().trim();
    final driverId = data['driverId']?.toString().trim() ?? '';
    final driverName = data['driverName']?.toString().trim() ?? '';
    final busNumber = data['busNumber']?.toString().trim() ?? '';
    final busPlate = data['busPlate']?.toString().trim() ?? '';
    final routeName =
        data['routeName']?.toString().trim() ?? data['busLabel']?.toString().trim() ?? '';

    final drv = driverId.isNotEmpty
        ? driverId
        : (driverName.isNotEmpty ? driverName : '—');
    final bus = busNumber.isNotEmpty
        ? busNumber
        : (busPlate.isNotEmpty && busPlate != '—' ? busPlate : (busId.isNotEmpty && busId != 'UNKNOWN' ? busId : '—'));
    final rte = routeName.isNotEmpty ? routeName : '—';
    final staff = staffLine != null && staffLine.isNotEmpty ? staffLine : '—';

    final registryBlock = StringBuffer()
      ..writeln('Left something?')
      ..writeln('Lost item / registry')
      ..writeln()
      ..writeln(
        fullMessage?.isNotEmpty == true
            ? fullMessage!
            : (data['message']?.toString().trim().isNotEmpty == true
                ? data['message']!.toString().trim()
                : 'No details in message.'),
      )
      ..writeln()
      ..writeln('Staff — $staff')
      ..writeln('DRV $drv')
      ..writeln('BUS $bus')
      ..writeln('RTE $rte');

    final title = email.isNotEmpty
        ? '$email · LOST'
        : (unknown ? 'Lost item (passenger)' : 'Lost item — your bus');
    final body = registryBlock.toString().trim();
    final at = DateTime.tryParse(data['createdAt']?.toString() ?? '') ?? DateTime.now();

    if (!mounted) return;
    setState(() {
      final lid = 'lost-$id';
      _lostItemAlerts.removeWhere((x) => x.id == lid);
      _lostItemAlerts.insert(
        0,
        TacticalNotificationItem(
          id: lid,
          title: title,
          body: body,
          at: at,
          category: TacticalNotifCategory.lostFound,
        ),
      );
      while (_lostItemAlerts.length > 20) {
        _lostItemAlerts.removeLast();
      }
    });

    if (!unknown && mine.isNotEmpty && busId == mine) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              'Lost item report for your bus ($mine). Open the tactical feed (bell).',
              style: const TextStyle(fontSize: 13),
            ),
            duration: const Duration(seconds: 8),
            backgroundColor: TacticalColors.obsidianElevated,
          ),
        );
      });
    }
  }

  void _startConnectivityWatch() {
    _connectivitySub?.cancel();
    _connectivitySub = null;
    if (kIsWeb) return;
    _connectivitySub = Connectivity().onConnectivityChanged.listen((List<ConnectivityResult> r) {
      if (r.contains(ConnectivityResult.none)) return;
      unawaited(_flushGpsOutbox());
      unawaited(_flushTicketOutbox());
      unawaited(_flushSosOutbox());
    });
  }

  Future<void> _flushGpsOutbox() async {
    final t = _token ?? '';
    if (t.isEmpty || _ticketing.isEmpty || !_beaconLive) return;
    if (!kIsWeb) {
      final links = await Connectivity().checkConnectivity();
      if (links.contains(ConnectivityResult.none)) return;
    }
    final pending = await _gpsOutbox.drainAll();
    if (pending.isEmpty) return;
    try {
      await _api.postLiveLocationBatch(
        attendantToken: t,
        ticketingToken: _ticketing,
        points: pending,
      );
    } catch (_) {
      for (final p in pending) {
        await _gpsOutbox.enqueue(p);
      }
    }
  }

  /// Drains queued offline tickets (see TicketingPage._issue -> TicketOutboxStore.enqueue).
  /// Each carries its own idempotency key, so a ticket that already synced on a prior attempt
  /// (e.g. the POST succeeded but the response never arrived) is returned by the server rather
  /// than duplicated.
  Future<void> _flushTicketOutbox() async {
    final t = _token ?? '';
    if (t.isEmpty || _ticketing.isEmpty) return;
    if (!kIsWeb) {
      final links = await Connectivity().checkConnectivity();
      if (links.contains(ConnectivityResult.none)) return;
    }
    final pending = await _ticketOutbox.drainAll();
    if (pending.isEmpty) return;
    for (final ticket in pending) {
      final r = await _api.issueTicket(
        attendantToken: t,
        ticketingToken: _ticketing,
        passengerId: ticket.passengerId,
        passengerName: ticket.passengerName,
        from: ticket.from,
        to: ticket.to,
        category: ticket.category,
        fare: ticket.fare,
        busNumber: ticket.busNumber,
        clientRequestId: ticket.clientRequestId,
      );
      if (!r.ok) {
        await _ticketOutbox.requeue(ticket);
      }
    }
  }

  /// Drains queued offline SOS alerts (see _sendSos -> SosOutboxStore.enqueue).
  Future<void> _flushSosOutbox() async {
    final t = _token ?? '';
    if (t.isEmpty || _ticketing.isEmpty) return;
    if (!kIsWeb) {
      final links = await Connectivity().checkConnectivity();
      if (links.contains(ConnectivityResult.none)) return;
    }
    final pending = await _sosOutbox.drainAll();
    if (pending.isEmpty) return;
    for (final alert in pending) {
      final lat = (alert['latitude'] as num?)?.toDouble();
      final lng = (alert['longitude'] as num?)?.toDouble();
      if (lat == null || lng == null || !GpsSignalWatchdog.isValidFix(lat, lng)) {
        continue; // drainAll already filters these; this is a second gate before transmission.
      }
      final r = await _api.postAttendantSos(
        attendantToken: t,
        ticketingToken: _ticketing,
        latitude: lat,
        longitude: lng,
        level: (alert['level'] ?? 'emergency').toString(),
        note: alert['note']?.toString(),
      );
      if (!r.ok) {
        await _sosOutbox.enqueue(
          level: (alert['level'] ?? 'emergency').toString(),
          note: (alert['note'] ?? '').toString(),
          latitude: lat,
          longitude: lng,
        );
      }
    }
  }

  /// Admin Command Center Socket.io — GPS ingest + lost-item alerts + route flip.
  Future<void> _reauthenticateLiveFleetSocket() async {
    if (_ticketing.isEmpty) return;
    try {
      _liveFleet ??= LiveFleetSocket();
      if (!_liveFleet!.isConnected) {
        await _liveFleet!.connect();
      }
      if (!_liveFleet!.isConnected) return;
      final ok = await _liveFleet!.authenticate(_ticketing);
      if (!ok) return;
      _liveFleet!.ensureAttendantRouteFlipListener(_onAttendantRouteFlip);
      _liveFleet!.ensureCommandAlertListener(_onCommandAlert);
    } catch (_) {
      /* REST fallback still runs */
    }
  }

  Future<void> _ensureLiveFleetSocket() async {
    await _reauthenticateLiveFleetSocket();
  }

  void _onAttendantRouteFlip(Map<String, dynamic> data) {
    if (!mounted) return;
    final busId = data['busId']?.toString() ?? '';
    final mine = _assignment?.bus?.busId ?? '';
    if (busId.isEmpty || mine.isEmpty || busId != mine) return;
    final termRaw = data['terminalName']?.toString().trim() ?? '';
    final term = termRaw.isNotEmpty ? termRaw : 'Terminal';
    final ret = data['returnToward']?.toString().trim() ?? '';
    final msgRaw = data['message']?.toString().trim() ?? '';
    final msg = msgRaw.isNotEmpty
        ? msgRaw
        : 'Welcome to $term! Route flipped. Ready for return trip${ret.isNotEmpty ? ' to $ret' : ''}?';

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showDialog<void>(
        context: context,
        barrierDismissible: true,
        builder: (ctx) => AlertDialog(
          title: const Text('Arrival confirmed'),
          content: Text(msg, style: const TextStyle(fontSize: 15, height: 1.35)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Later'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.of(ctx).pop();
                final t = _token ?? '';
                final tick = _ticketing;
                if (t.isNotEmpty && tick.isNotEmpty) {
                  try {
                    await _api.postTripSegmentAck(
                      attendantToken: t,
                      ticketingToken: tick,
                    );
                  } catch (_) {}
                  await _resolveAssignment(t, tick);
                }
              },
              child: const Text('Start new trip'),
            ),
          ],
        ),
      );
    });
  }

  Future<void> _loadToken() async {
    final t = await _session.getToken();
    final tick = (await _session.getTicketingToken()) ?? '';
    if (!mounted) return;
    setState(() {
      _token = t;
      _ticketing = tick;
      _booting = false;
    });
    if (t != null && t.isNotEmpty) {
      if (tick.isNotEmpty) {
        unawaited(_refreshCompanyTitleFromAdmin());
      }
      if (tick.isEmpty && mounted) {
        SchedulerBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text(
                'Missing ticketing session — the admin map will not update. Sign out and sign in again.',
              ),
              duration: const Duration(seconds: 10),
              backgroundColor: TacticalColors.alertRed,
            ),
          );
        });
      }
      unawaited(_resolveAssignment(t, tick));
      unawaited(_refreshAttendantSessionPolicy());
      _startAttendantSessionPolicyPolling();
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_runLocationAccessPreface());
      });
    }
  }

  Future<void> _refreshAttendantSessionPolicy() async {
    try {
      final p = await _api.fetchAttendantSessionPolicy();
      if (!mounted) return;
      setState(() {
        _sessionTimeoutMinutes = p.sessionTimeoutMinutes;
        _sessionPolicyApplyAttendant = p.securityPolicyApplyAttendant;
      });
    } catch (_) {}
  }

  void _startAttendantSessionPolicyPolling() {
    _sessionPolicyPollTimer?.cancel();
    _sessionPolicyPollTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      if (_token == null || _token!.isEmpty) return;
      unawaited(_refreshAttendantSessionPolicy());
    });
  }

  void _stopAttendantSessionPolicyPolling() {
    _sessionPolicyPollTimer?.cancel();
    _sessionPolicyPollTimer = null;
  }

  void _onInactivitySessionExpired() {
    unawaited(_signOutDueToIdle());
  }

  Future<void> _signOutDueToIdle() async {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(
        content: Text('Signed out — idle session limit reached (admin policy).'),
        duration: Duration(seconds: 4),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 400));
    if (!mounted) return;
    await _signOut();
  }

  void _markLocationIntroComplete() {
    if (!mounted) return;
    if (!_locationIntroComplete) {
      setState(() => _locationIntroComplete = true);
    }
    unawaited(_tryStartLiveAfterLocationIntro());
  }

  /// Shown once after login: glass intro, then Geolocator permission (browser prompt only after “Sync”).
  Future<void> _runLocationAccessPreface() async {
    if (!mounted || _token == null || _token!.isEmpty) return;
    if (_webMockGpsEnabled()) {
      _markLocationIntroComplete();
      return;
    }
    try {
      final perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.whileInUse || perm == LocationPermission.always) {
        if (!kIsWeb) {
          try {
            await Permission.locationWhenInUse.request();
            await Permission.locationAlways.request();
          } catch (_) {}
        }
        _markLocationIntroComplete();
        return;
      }
    } catch (_) {}

    if (!mounted) return;
    final result = await showLocationAccessIntroDialog(context);
    if (!mounted) return;
    if (result == LocationAccessIntroResult.denied) {
      await showLocationDeniedOperationsDialog(context);
    }
    if (!mounted) return;
    if (result == LocationAccessIntroResult.serviceDisabled) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Location services are off. Turn them on on the Home screen, then tap Sync My Location.',
          ),
        ),
      );
    }
    _markLocationIntroComplete();
  }

  Future<void> _tryStartLiveAfterLocationIntro() async {
    if (!mounted || !_locationIntroComplete) return;
    if (!_assignmentReady || _assignment == null) return;
    final a = _assignment!;
    if (!a.assigned || a.bus == null || _beaconLive) return;
    await _onGoLive();
    if (!mounted) return;
    if (a.assigned && a.bus != null && !_beaconLive) {
      _startGpsWatch();
    }
  }

  Future<void> _resolveAssignment(String attendantToken, String ticketingToken) async {
    try {
      final a = await _api.fetchBusAssignment(
        attendantToken: attendantToken,
        ticketingToken: ticketingToken,
      );
      if (mounted) {
        setState(() {
          _assignment = a;
          _assignmentReady = true;
        });
      }
      // Keep the last-known-good assignment on disk so a later fetch failure (offline, timeout)
      // can fall back to it instead of presenting as "unassigned" — see the catch block below.
      unawaited(_assignmentCache.save(a));
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          unawaited(_tryStartLiveAfterLocationIntro());
        });
      }
    } catch (_) {
      // A failed fetch (offline, timeout) is NOT the same thing as "no bus assigned" — only fall
      // back to genuinely-unassigned when nothing has ever been cached (e.g. the very first
      // launch happens to be offline). Otherwise trust the last assignment this device actually
      // saw from the server, so GPS/ticketing/beacon-lock keep working offline mid-shift.
      final cached = await _assignmentCache.load();
      if (mounted) {
        setState(() {
          _assignment = cached ?? const ApiBusAssignment(assigned: false, bus: null);
          _assignmentReady = true;
        });
      }
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          unawaited(_tryStartLiveAfterLocationIntro());
        });
      }
    }
    if (mounted && ticketingToken.isNotEmpty) {
      unawaited(_reauthenticateLiveFleetSocket());
      unawaited(_refreshCompanyTitleFromAdmin());
    }
  }

  Future<void> _refreshCompanyTitleFromAdmin() async {
    final t = _token ?? '';
    final tick = _ticketing;
    if (t.isEmpty || tick.isEmpty) return;
    try {
      final hud = await _api.fetchStaffProfileHud(attendantToken: t, ticketingToken: tick);
      final name = hud.company.name.trim();
      if (!mounted) return;
      setState(() {
        _companyTitle = name.isNotEmpty ? name : kAppCompanyName;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _companyTitle = kAppCompanyName);
    }
  }

  bool get _showBeaconLock {
    if (!_assignmentReady || _assignment == null) return false;
    final a = _assignment!;
    return a.assigned && a.bus != null && !_beaconLive;
  }

  bool get _assignedBus {
    final a = _assignment;
    return a != null && a.assigned && a.bus != null;
  }

  bool get _liveSessionUnlocked {
    return _assignedBus && _beaconLive && !_gpsLost;
  }

  Future<bool> _gpsHealthy() async {
    if (_webMockGpsEnabled()) return true;
    if (kIsWeb && _webFallbackGps) return true;
    if (!await Geolocator.isLocationServiceEnabled()) return false;
    final p = await Geolocator.checkPermission();
    if (p == LocationPermission.denied || p == LocationPermission.deniedForever) return false;
    return true;
  }

  void _startGpsWatch() {
    _gpsWatchTimer?.cancel();
    _gpsWatchTimer = Timer.periodic(const Duration(seconds: 4), (_) async {
      if (!mounted) return;
      if (!_beaconLive && _assignedBus && !_beaconBusy) {
        final ready = await _gpsHealthy();
        if (ready && mounted) {
          await _onGoLive();
        }
        return;
      }
      if (!_beaconLive || !mounted) return;

      // Mock/web-fallback GPS never reports OS-level service/permission state — treat both as
      // healthy, same as _gpsHealthy() does for those modes.
      final bypassOsChecks = _webMockGpsEnabled() || (kIsWeb && _webFallbackGps);
      final serviceEnabled = bypassOsChecks || await Geolocator.isLocationServiceEnabled();
      final perm = bypassOsChecks ? LocationPermission.whileInUse : await Geolocator.checkPermission();
      final permissionGranted =
          bypassOsChecks || perm == LocationPermission.whileInUse || perm == LocationPermission.always;
      _gpsWatchdog
        ..updateServiceEnabled(serviceEnabled)
        ..updatePermissionGranted(permissionGranted);

      if (!mounted) return;
      if (!serviceEnabled || !permissionGranted) {
        _pingTimer?.cancel();
        setState(() => _gpsLost = true);
        return;
      }
      _checkGpsSignalStale();
    });
  }

  /// Backend fails this phone over to LILYGO hardware after PHONE_GPS_STALE_TIMEOUT_MS (10s) with no
  /// valid fresh fix — see Backend/Admin_Backend/config/gpsThresholds.js. _gpsWatchdog uses that same
  /// 10s window (GpsSignalWatchdog.defaultStaleTimeout) so the attendant's warning lines up with the
  /// point the backend itself would already be routing around a dead phone GPS. Checked on a timer
  /// (not just from a thrown exception) because a weak/indoor fix can resolve to a stale cached
  /// position with no exception at all, which would otherwise leave _pushOnePingOnce's catch-block
  /// warning untouched and the attendant never told anything is wrong.
  void _checkGpsSignalStale() {
    if (!mounted) return;
    final now = DateTime.now();
    final status = _gpsWatchdog.statusAt(now);
    final lastFix = _gpsWatchdog.lastValidFixAt;
    final startedAt = _gpsWatchdog.watchStartedAt;
    final staleSeconds = lastFix != null
        ? now.difference(lastFix).inSeconds
        : (startedAt != null ? now.difference(startedAt).inSeconds : null);
    final msg = GpsSignalWatchdog.messageFor(status, staleSeconds: staleSeconds);
    // Only ever *sets* a warning here — clearing one back to null on a healthy fix is the
    // success branch of _pushOnePingOnce's job, so an unrelated error there (e.g. "GPS queued,
    // no data connection") set moments earlier isn't silently wiped by this independent timer.
    if (msg == null || msg == _mapSyncError) return;
    setState(() => _mapSyncError = msg);
  }

  Future<void> _onRetryGpsVisibility() async {
    final ok = await _gpsHealthy();
    if (!mounted) return;
    if (ok) {
      setState(() => _gpsLost = false);
      _startPingLoop();
      _startGpsWatch();
      if (kIsWeb && !_webMockGpsEnabled()) {
        _startWebGpsStream();
      }
      await _pushOnePing();
    } else {
      setState(() {});
    }
  }

  Future<void> _onGoLive() async {
    setState(() {
      _beaconBusy = true;
      _gpsBlocked = false;
    });
    try {
      if (_webMockGpsEnabled()) {
        if (mounted) {
          setState(() {
            _beaconLive = true;
            _gpsBlocked = false;
            _gpsLost = false;
          });
        }
        _startPingLoop();
        _startGpsWatch();
        _startConnectivityWatch();
        await _pushOnePing(precisionHandshake: true);
        if (mounted) {
          SchedulerBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Web demo GPS ($_kMockGpsLat, $_kMockGpsLng) — admin map should update. Use a real device for production.',
                  style: const TextStyle(fontSize: 13),
                ),
                duration: const Duration(seconds: 6),
                backgroundColor: MintObsidian.mint.withValues(alpha: 0.92),
              ),
            );
          });
        }
        return;
      }

      final enabled = await Geolocator.isLocationServiceEnabled();
      if (!enabled) {
        if (mounted) setState(() => _gpsBlocked = true);
        return;
      }

      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
        if (kIsWeb) {
          await _activateWebFallbackBeacon(
            snackMessage:
                'Location permission blocked — using demo coordinates (${_kWebFallbackLat.toStringAsFixed(4)}, ${_kWebFallbackLng.toStringAsFixed(4)}) so Command still sees your bus. Allow location in the browser for accurate tracking.',
          );
          return;
        }
        if (mounted) setState(() => _gpsBlocked = true);
        return;
      }

      if (!kIsWeb) {
        final whenInUse = await Permission.locationWhenInUse.request();
        if (!whenInUse.isGranted) {
          if (mounted) setState(() => _gpsBlocked = true);
          return;
        }
        await Permission.locationAlways.request();
      }

      try {
        await Geolocator.getCurrentPosition(
          locationSettings: _pingLocationSettings(precision: true),
        );
      } catch (_) {
        if (mounted) {
          setState(() => _gpsBlocked = true);
          if (kIsWeb) {
            SchedulerBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: const Text(
                    'Browser GPS failed — the admin map will stay empty on web. Run on Android/iPhone, or add '
                    '--dart-define=MOCK_GPS_LAT=8.1477 --dart-define=MOCK_GPS_LNG=125.1324 for a local demo.',
                  ),
                  duration: const Duration(seconds: 12),
                  backgroundColor: TacticalColors.alertRed,
                ),
              );
            });
          }
        }
        return;
      }

      if (mounted) {
        setState(() {
          _beaconLive = true;
          _gpsBlocked = false;
          _gpsLost = false;
          _webFallbackGps = false;
        });
      }
      _startPingLoop();
      _startGpsWatch();
      _startConnectivityWatch();
      if (kIsWeb && !_webMockGpsEnabled()) {
        _startWebGpsStream();
      }
      await _pushOnePing(precisionHandshake: true);
    } finally {
      if (mounted) setState(() => _beaconBusy = false);
    }
  }

  void _startPingLoop() {
    _pingTimer?.cancel();
    // Fresh grace window for the stale-signal watchdog (_checkGpsSignalStale) so a just-started
    // session isn't flagged before its first ping has had a chance to land.
    _gpsWatchdog.reset();
    _gpsWatchdog.start(DateTime.now());
    // Phone is the primary GPS source (see Backend/Admin_Backend/config/gpsThresholds.js —
    // PHONE_GPS_TIMEOUT_MS assumes ~3s cadence with headroom before LILYGO takes over).
    _pingTimer = Timer.periodic(const Duration(seconds: 3), (_) => _pushOnePing());
  }

  Future<void> _pushOnePing({bool precisionHandshake = false}) async {
    if (_pingInFlight) return;
    _pingInFlight = true;
    try {
      await _pushOnePingOnce(precisionHandshake: precisionHandshake);
    } finally {
      _pingInFlight = false;
    }
  }

  Future<void> _pushOnePingOnce({bool precisionHandshake = false}) async {
    final t = _token ?? '';
    if (t.isEmpty || !_beaconLive || _gpsLost) return;
    if (_ticketing.isEmpty) {
      if (mounted) {
        setState(() {
          _mapSyncError =
              'Missing operator token after login — admin cannot accept GPS. Sign out and sign in again (Bus Attendant + Admin backends must share JWT_SECRET).';
        });
      }
      return;
    }
    try {
      // Connect socket before waiting on Geolocation so the first fix reaches Command with minimal delay.
      await _ensureLiveFleetSocket();
      late final double lat;
      late final double lng;
      double? speedKph;
      double? heading;
      DateTime? fixTime; // when the GPS fix was taken (not when it was sent)
      if (_webMockGpsEnabled()) {
        lat = _kMockGpsLat;
        lng = _kMockGpsLng;
        speedKph = null;
        heading = null;
      } else if (kIsWeb && _webFallbackGps) {
        lat = _kWebFallbackLat;
        lng = _kWebFallbackLng;
        speedKph = null;
        heading = null;
      } else if (kIsWeb && _lastWebFix != null) {
        final p = _lastWebFix!;
        lat = p.latitude;
        lng = p.longitude;
        speedKph = p.speed.isFinite ? p.speed * 3.6 : null;
        heading = p.heading.isFinite ? p.heading : null;
        fixTime = p.timestamp;
      } else {
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: _pingLocationSettings(precision: precisionHandshake),
        );
        lat = pos.latitude;
        lng = pos.longitude;
        speedKph = pos.speed.isFinite ? pos.speed * 3.6 : null;
        heading = pos.heading.isFinite ? pos.heading : null;
        fixTime = pos.timestamp;
      }

      final tier = await classifyNetworkSignalTier();
      final clientIso = (fixTime ?? DateTime.now()).toUtc().toIso8601String();
      Map<String, dynamic> outboxPoint() => {
            'latitude': lat,
            'longitude': lng,
            if (speedKph != null) 'speedKph': speedKph,
            if (heading != null) 'heading': heading,
            'signal': tier,
            'clientRecordedAt': clientIso,
            if (precisionHandshake) 'forceSync': true,
          };

      if (tier == 'offline') {
        await _gpsOutbox.enqueue(outboxPoint());
        if (mounted) {
          setState(() {
            _mapSyncError = 'No data connection — GPS queued (${_gpsOutbox.length} pending)';
          });
        }
        return;
      }

      final viaSocket = _liveFleet?.emitLocation(
            latitude: lat,
            longitude: lng,
            speedKph: speedKph,
            heading: heading,
            forceSync: precisionHandshake,
            signal: tier,
            clientRecordedAt: clientIso,
          ) ??
          false;
      if (!viaSocket) {
        try {
          await _api.postLiveLocation(
            attendantToken: t,
            ticketingToken: _ticketing,
            latitude: lat,
            longitude: lng,
            speedKph: speedKph,
            heading: heading,
            forceSync: precisionHandshake,
            signal: tier,
            clientRecordedAt: clientIso,
          );
        } catch (_) {
          await _gpsOutbox.enqueue(outboxPoint());
          rethrow;
        }
      }
      unawaited(_flushGpsOutbox());
      // A silently-invalid fix (e.g. (0,0) before a real lock) must not read as a healthy signal —
      // recordFix rejects it and lastValidFixAt / the banner below stay untouched.
      final accepted = _gpsWatchdog.recordFix(DateTime.now(), latitude: lat, longitude: lng);
      if (accepted && mounted) {
        setState(() {
          _mapSyncError = null;
        });
      }
    } catch (e) {
      if (!mounted) return;
      final msg = _api.mapRequestFailure('Live map sync', e);
      setState(() {
        _mapSyncError =
            msg.length > 220 ? '${msg.substring(0, 217)}…' : msg;
      });
    }
  }

  Future<void> _signOut() async {
    final t = _token ?? '';
    final tick = _ticketing;
    _stopAttendantSessionPolicyPolling();
    _pingTimer?.cancel();
    _gpsWatchTimer?.cancel();
    _pingTimer = null;
    _gpsWatchTimer = null;
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _stopWebGpsStream();
    _webFallbackGps = false;
    if (t.isNotEmpty) {
      try {
        await _api.postEndLiveSession(attendantToken: t, ticketingToken: tick);
      } catch (_) {}
    }
    try {
      _liveFleet?.logout();
    } catch (_) {}
    _liveFleet?.disconnect();
    _liveFleet = null;
    // Best-effort, safe to call even for a password-authenticated session (no-op if there's no
    // Google session) — clears the native Google account cache so the next "Continue with
    // Google" shows the account picker again instead of silently reusing this one.
    try {
      await GoogleAuthService().signOut();
    } catch (_) {}
    await _session.clear();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute<void>(
        builder: (_) => LoginScreen(
          isDarkMode: widget.isDarkMode,
          onToggleDarkMode: widget.onToggleDarkMode,
        ),
      ),
      (_) => false,
    );
  }

  Future<void> _confirmAndSos(BuildContext context) async {
    await HapticFeedback.lightImpact();
    if (!context.mounted) return;
    final result = await showSosAlertDialog(context);
    if (result == null || !context.mounted) return;
    await _sendSos(
      context,
      level: result.level.apiValue,
      note: result.note,
    );
  }

  Future<void> _sendSos(
    BuildContext context, {
    required String level,
    String note = '',
  }) async {
    final t = _token ?? '';
    if (t.isEmpty) return;

    const locationUnavailableMessage =
        'Location is not available yet. Please wait for a valid GPS fix before submitting.';
    void showLocationUnavailable() {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(locationUnavailableMessage),
          backgroundColor: TacticalColors.alertRed,
        ),
      );
    }

    Position pos;
    try {
      pos = await Geolocator.getCurrentPosition(
        locationSettings: kIsWeb
            ? WebSettings(
                accuracy: LocationAccuracy.best,
                distanceFilter: 0,
                maximumAge: Duration.zero,
                timeLimit: const Duration(seconds: 45),
              )
            : const LocationSettings(
                accuracy: LocationAccuracy.best,
                distanceFilter: 0,
                timeLimit: Duration(seconds: 40),
              ),
      );
    } catch (e) {
      debugPrint('[SOS] could not acquire a location fix: $e');
      showLocationUnavailable();
      return;
    }
    // Never fabricate or send a (0,0)/out-of-range reading — the attendant must wait for a real fix.
    if (!GpsSignalWatchdog.isValidFix(pos.latitude, pos.longitude)) {
      showLocationUnavailable();
      return;
    }

    try {
      final r = await _api.postAttendantSos(
        attendantToken: t,
        ticketingToken: _ticketing,
        latitude: pos.latitude,
        longitude: pos.longitude,
        level: level,
        note: note.isEmpty ? null : note,
      );
      if (!context.mounted) return;
      if (r.ok) {
        final emailOk = r.emailNotify == 'sent';
        final smsOk = r.smsNotify == 'sent';
        final iconColor = smsOk
            ? MintObsidian.mint
            : (emailOk ? TacticalColors.amberSignal : TacticalColors.alertRed);
        await showDialog<void>(
          context: context,
          barrierDismissible: true,
          builder: (ctx) => AlertDialog(
            icon: Icon(
              Icons.warning_amber_rounded,
              color: iconColor,
              size: 48,
            ),
            title: const Text('SOS sent'),
            content: Text(
              'SOS sent — help is on the way.',
              style: GoogleFonts.plusJakartaSans(fontSize: 15, height: 1.4),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('OK'),
              ),
            ],
          ),
        );
      } else if (r.isConnectivityFailure) {
        // No connection right now — queue it. Drained automatically the moment connectivity
        // returns (see _startConnectivityWatch -> _flushSosOutbox). Not a substitute for a real
        // no-signal-at-all emergency, but closes the "spotty data, brief dead zone" gap.
        await _sosOutbox.enqueue(level: level, note: note, latitude: pos.latitude, longitude: pos.longitude);
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text(
              'No connection — SOS queued. It will send automatically the moment you\'re back online.',
            ),
            backgroundColor: TacticalColors.amberSignal,
            duration: const Duration(seconds: 6),
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('Could not send SOS. Please try again or contact dispatch directly.'),
            backgroundColor: TacticalColors.alertRed,
          ),
        );
      }
    } catch (e) {
      debugPrint('[SOS] send failed: $e');
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('Could not send SOS. Please try again or contact dispatch directly.'),
          backgroundColor: TacticalColors.alertRed,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_booting) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    final token = _token ?? '';
    if (token.isEmpty) {
      return LoginScreen(
        isDarkMode: widget.isDarkMode,
        onToggleDarkMode: widget.onToggleDarkMode,
      );
    }

    final bus = _assignment?.bus;

    final homePage = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_liveSessionUnlocked &&
            _mapSyncError != null &&
            _mapSyncError!.trim().isNotEmpty)
          Material(
            color: TacticalColors.alertRed.withValues(alpha: 0.18),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Text(
                _mapSyncError!.trim(),
                style: GoogleFonts.plusJakartaSans(
                  color: Colors.white.withValues(alpha: 0.92),
                  fontSize: 12,
                  height: 1.35,
                ),
              ),
            ),
          ),
        Expanded(
          child: DashboardPage(
            displayName: widget.displayName,
            authToken: token,
            ticketingToken: _ticketing,
            onSos: () => _confirmAndSos(context),
          ),
        ),
      ],
    );

    return AttendantInactivityWatcher(
      enabled: _sessionPolicyApplyAttendant,
      inactivityMinutes: _sessionTimeoutMinutes,
      onInactiveTimeout: _onInactivitySessionExpired,
      child: Scaffold(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        appBar: AppBar(
          backgroundColor: Theme.of(context).scaffoldBackgroundColor,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          foregroundColor: Theme.of(context).colorScheme.onSurface,
          title: Text(
            _companyTitle,
            style: GoogleFonts.syne(fontWeight: FontWeight.w700, fontSize: 18, letterSpacing: 0.6),
          ),
          actions: [
            TacticalNotificationAction(
              hasActiveAlert: _hasUnseenAlerts,
              onPressed: () {
                final items = _notificationItems();
                setState(() {
                  _seenAlertKeys
                    ..clear()
                    ..addAll(items.map((n) => n.id));
                });
                TacticalNotificationPanel.open(context, items: items);
              },
            ),
          ],
        ),
        body: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                IndexedStack(
                  index: _index,
                  children: [
                    homePage,
                    TicketingPage(
                      authToken: token,
                      ticketingToken: _ticketing,
                      busNumber: bus?.busNumber ?? '',
                      editBootstrap: _ticketEditBootstrap,
                      onEditBootstrapConsumed: () {
                        if (mounted) setState(() => _ticketEditBootstrap = null);
                      },
                      onFocusPassengerTickets: () {
                        if (mounted) {
                          setState(() {
                            _index = 2;
                            _passengerTicketsEpoch++;
                          });
                        }
                      },
                      onTicketIssued: () {
                        if (mounted) setState(() => _passengerTicketsEpoch++);
                      },
                      onTicketCorrected: () {
                        if (mounted) setState(() => _passengerTicketsEpoch++);
                      },
                    ),
                    PassengerPage(
                      key: ValueKey<int>(_passengerTicketsEpoch),
                      authToken: token,
                      ticketingToken: _ticketing,
                      assignedBusNumber: bus?.busNumber ?? '',
                      onEditAuthorized: (session) {
                        if (!mounted) return;
                        setState(() {
                          _ticketEditBootstrap = session;
                          _index = 1;
                        });
                      },
                    ),
                    ProfilePage(
                      authToken: token,
                      ticketingToken: _ticketing,
                      onSignOut: _signOut,
                      isDarkMode: widget.isDarkMode,
                      onToggleDarkMode: widget.onToggleDarkMode,
                    ),
                  ],
                ),
                if (_showBeaconLock && bus != null)
                  Positioned.fill(
                    child: BeaconLockHandshake(
                      gpsBlocked: _gpsBlocked,
                      busy: _beaconBusy,
                      onSyncLocation: _onGoLive,
                    ),
                  ),
                if (_gpsLost && _assignedBus)
                  Positioned.fill(
                    child: GpsVisibilityLostOverlay(
                      onRetry: _onRetryGpsVisibility,
                    ),
                  ),
              ],
            ),
          ),
          Builder(
            builder: (context) {
              final isDark = Theme.of(context).brightness == Brightness.dark;
              final unselectedIconColor = isDark ? MintObsidian.textSecondary : const Color(0xFF64748B);
              return Theme(
                data: Theme.of(context).copyWith(
                  navigationBarTheme: NavigationBarThemeData(
                    indicatorColor: const Color(0xFF5EE396).withValues(alpha: 0.28),
                    labelTextStyle: WidgetStateProperty.resolveWith((states) {
                      final selected = states.contains(WidgetState.selected);
                      return TextStyle(
                        fontSize: 11,
                        fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                        letterSpacing: 0.2,
                        color: selected ? const Color(0xFF5EE396) : unselectedIconColor,
                      );
                    }),
                  ),
                ),
                child: NavigationBar(
                  backgroundColor: isDark ? MintObsidian.surface : Colors.white,
                  surfaceTintColor: Colors.transparent,
                  shadowColor: Colors.black54,
                  elevation: 12,
                  height: 72,
                  labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
                  selectedIndex: _index,
                  onDestinationSelected: (i) {
                    final prev = _index;
                    setState(() {
                      _index = i;
                      if (i == 2 && prev != 2) {
                        _passengerTicketsEpoch++;
                      }
                    });
                  },
                  destinations: [
                    NavigationDestination(
                      icon: Icon(Icons.home_outlined, color: unselectedIconColor),
                      selectedIcon: const Icon(Icons.home_rounded, color: Color(0xFF5EE396)),
                      label: 'Home',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.confirmation_number_outlined, color: unselectedIconColor),
                      selectedIcon: const Icon(Icons.confirmation_number_rounded, color: Color(0xFF5EE396)),
                      label: 'Tickets',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.groups_outlined, color: unselectedIconColor),
                      selectedIcon: const Icon(Icons.groups_rounded, color: Color(0xFF5EE396)),
                      label: 'Passengers',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.person_outline_rounded, color: unselectedIconColor),
                      selectedIcon: const Icon(Icons.person_rounded, color: Color(0xFF5EE396)),
                      label: 'Profile',
                    ),
                  ],
                ),
              );
            },
          ),
        ],
      ),
      ),
    );
  }
}
