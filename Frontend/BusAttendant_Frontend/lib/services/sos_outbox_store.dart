import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'gps_signal_watchdog.dart';

const _kMaxAlerts = 20;
const _kFileName = 'sos_outbox.json';

/// Queues SOS alerts when the device cannot reach the server; flush in order when online.
/// Same JSON-file-on-disk pattern as GpsOutboxStore/TicketOutboxStore. SOS payloads are small
/// (level, note, lat/lng, timestamp) and need no fare-style pre-computation, so this is a
/// straightforward enqueue-and-retry queue — no idempotency key needed since the backend
/// `/attendant-sos` handler just appends a SecurityLog entry (a duplicate is a harmless extra
/// alert, not a duplicate financial record).
class SosOutboxStore {
  List<Map<String, dynamic>> _cache = [];

  Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_kFileName');
  }

  Future<void> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) {
        _cache = [];
        return;
      }
      final raw = await f.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        _cache = decoded.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
      } else {
        _cache = [];
      }
    } catch (_) {
      _cache = [];
    }
  }

  Future<void> _persist() async {
    try {
      final f = await _file();
      await f.parent.create(recursive: true);
      await f.writeAsString(jsonEncode(_cache));
    } catch (_) {}
  }

  int get length => _cache.length;

  /// Returns false (and queues nothing) when [latitude]/[longitude] aren't a real GPS fix — e.g.
  /// (0,0) or out of range — so a report taken before the device has a lock can never sit in the
  /// outbox waiting to be sent with a location that was never real.
  Future<bool> enqueue({
    required String level,
    required String note,
    required double latitude,
    required double longitude,
  }) async {
    if (!GpsSignalWatchdog.isValidFix(latitude, longitude)) return false;
    await load();
    _cache.add({
      'level': level,
      'note': note,
      'latitude': latitude,
      'longitude': longitude,
      'queuedAt': DateTime.now().toUtc().toIso8601String(),
    });
    while (_cache.length > _kMaxAlerts) {
      _cache.removeAt(0);
    }
    await _persist();
    return true;
  }

  /// Returns only entries with a valid coordinate pair — defends against any pre-existing queued
  /// file written before this validation existed, or a file edited/corrupted on disk. Anything
  /// dropped here is gone for good rather than resurfacing on every future drain.
  Future<List<Map<String, dynamic>>> drainAll() async {
    await load();
    final out = List<Map<String, dynamic>>.from(_cache);
    _cache = [];
    await _persist();
    return out.where((e) {
      final lat = (e['latitude'] as num?)?.toDouble();
      final lng = (e['longitude'] as num?)?.toDouble();
      return lat != null && lng != null && GpsSignalWatchdog.isValidFix(lat, lng);
    }).toList();
  }
}
