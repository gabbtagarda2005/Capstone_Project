const express = require("express");
const mongoose = require("mongoose");
const Bus = require("../models/Bus");
const GpsLog = require("../models/GpsLog");
const GpsHistory = require("../models/GpsHistory");
const IssuedTicketRecord = require("../models/IssuedTicketRecord");
const SecurityLog = require("../models/SecurityLog");
const { broadcastLocationUpdate, broadcastCommandAlert, broadcastBusAttendantOffline } = require("../sockets/socket");
const { requireAdminJwt } = require("../middleware/requireAdminJwt");
const { requireTicketIssuerJwt } = require("../middleware/requireTicketIssuerJwt");
const { normalizeBusId, healthStatusFromTicketCount } = require("../services/busMaintenance");
const {
  buildOperatorBusQuery,
  ingestAttendantGps,
  ingestDeviceGps,
} = require("../services/attendantGpsIngest");
const { ingestDeviceStatus } = require("../services/deviceStatusIngest");
const { deriveGpsSourceState, getSourceStatus, listBusIds } = require("../services/gpsSourceArbiter");
const { getSmsGatewayStatus } = require("../services/smsGpsReceiver");
const { SMS_GPS_INTERVAL_MS } = require("../config/gpsThresholds");
const {
  getFreeEtaMinutes,
  getAdvancedEtaMinutes,
  resolveNextTerminalForBus,
  getCorridorPolylineForBus,
} = require("../services/freeEtaEngine");
const { snapGpsToRoad } = require("../services/osrmTrafficService");
const { nearestPointOnPolyline } = require("../services/corridorGeometry");
const { getPortalSettingsLean } = require("../services/adminPortalSettingsService");
const { gpsStatusFromAgeMs, gpsFreshnessFromAgeMs, GPS_OFFLINE_THRESHOLD_MS } = require("../config/gpsThresholds");
const { computeBusCongestion } = require("../services/congestionEngine");
const { classifyDelay } = require("../services/delayClassifier");
const { recordAssignmentChange, closeOpenAssignmentsForBus } = require("../services/attendantAssignmentHistory");
const { notifyAdminsOfSos } = require("../services/sosAdminNotify");
const { authenticateDeviceIngest, normalizeHardwareLatLngBody } = require("../services/deviceIngestAuth");
const { deviceIngestLimiter } = require("../middleware/rateLimiters");
const { YMD_RE, manilaDayStartUtc, manilaDayEndUtc, manilaTodayYmd, addDaysYmd } = require("../services/manilaTime");

function normalizePlateForApi(raw) {
  const s = raw == null ? "" : String(raw).trim();
  if (!s || s === "—" || s === "-" || s === "–") return null;
  return s;
}

function mapBus(b) {
  if (!b) return null;
  let driverName = null;
  let driverLicense = null;
  if (b.driverId && typeof b.driverId === "object" && b.driverId.firstName) {
    driverName = `${b.driverId.firstName} ${b.driverId.lastName}`.trim();
    driverLicense = b.driverId.licenseNumber || null;
  }
  let attendantName = null;
  if (b.operatorPortalUserId && typeof b.operatorPortalUserId === "object") {
    const op = b.operatorPortalUserId;
    attendantName =
      `${op.firstName != null ? String(op.firstName) : ""} ${op.lastName != null ? String(op.lastName) : ""}`.trim() ||
      (op.email != null ? String(op.email) : null);
  }
  return {
    id: b._id.toString(),
    busId: b.busId,
    busNumber: b.busNumber || b.busId,
    imei: b.imei || null,
    plateNumber: normalizePlateForApi(b.plateNumber),
    // operatorId is the attendant identifier used by the frontend:
    // - numeric string when ticketing/MySQL is used
    // - ObjectId string when Mongo-only onboarding is used
    operatorId:
      b.operatorMysqlId != null
        ? String(b.operatorMysqlId)
        : b.operatorPortalUserId
          ? typeof b.operatorPortalUserId === "object" && b.operatorPortalUserId._id
            ? String(b.operatorPortalUserId._id)
            : String(b.operatorPortalUserId)
          : null,
    attendantName,
    driverId: b.driverId && typeof b.driverId === "object" && b.driverId._id ? String(b.driverId._id) : b.driverId ? String(b.driverId) : null,
    driverName,
    driverLicense,
    route: b.route || null,
    strictPickup: b.strictPickup === true,
    status: b.status,
    healthStatus: b.healthStatus || healthStatusFromTicketCount(b.ticketsIssued || 0),
    ticketsIssued: b.ticketsIssued ?? 0,
    lastUpdated: b.lastUpdated || b.updatedAt || null,
    lastSeenAt: b.lastSeenAt || null,
    createdAt: b.createdAt || null,
    seatCapacity: typeof b.seatCapacity === "number" && Number.isFinite(b.seatCapacity) && b.seatCapacity > 0 ? b.seatCapacity : 50,
    hubOrderLabels: Array.isArray(b.hubOrderLabels)
      ? b.hubOrderLabels.map((x) => String(x || "").trim()).filter(Boolean)
      : [],
    tripSegmentStartedAt: b.tripSegmentStartedAt || null,
    lastRouteFlipAt: b.lastRouteFlipAt || null,
  };
}

const IMEI_RE = /^\d{15}$/;

/**
 * Shared coordinate gate for attendant-submitted reports (SOS, incident). Rejects anything that
 * isn't a real GPS fix: missing/null, non-numeric (incl. numeric strings — the app always sends
 * real numbers), out of lat/lng range, or the (0,0) "null island" pair a device reports before it
 * has an actual fix. Used instead of a bare `=== undefined` check, which let all of those through.
 */
function isValidLatLng(latitude, longitude) {
  if (typeof latitude !== "number" || typeof longitude !== "number") return false;
  if (!Number.isFinite(latitude) || !Number.isFinite(longitude)) return false;
  if (latitude < -90 || latitude > 90) return false;
  if (longitude < -180 || longitude > 180) return false;
  if (latitude === 0 && longitude === 0) return false;
  return true;
}

function createBusesRouter(io) {
  const router = express.Router();

  /** Operator JWT: bus assigned to this attendant in Management Console */
  router.get("/assignment/me", requireTicketIssuerJwt, async (req, res) => {
    const q = buildOperatorBusQuery(req.ticketingUser?.sub);
    if (!q) {
      return res.status(400).json({ error: "Could not resolve operator id from token" });
    }
    try {
      const b = await Bus.findOne(q)
        .populate("driverId", "firstName lastName driverId licenseNumber")
        .lean();
      const inactive = Boolean(b && String(b.status || "").trim() === "Inactive");
      res.json({
        assigned: !!(b && !inactive),
        bus: b && !inactive ? mapBus(b) : null,
        ...(inactive ? { busDeactivated: true } : {}),
      });
    } catch (e) {
      res.status(500).json({ error: e.message });
    }
  });

  /**
   * Operator JWT: stream GPS for the bus assigned to this attendant (no device secret).
   * Body: { latitude, longitude, speedKph?, heading? }
   */
  router.post("/attendant-ping", requireTicketIssuerJwt, async (req, res) => {
    try {
      await ingestAttendantGps(io, broadcastLocationUpdate, req.ticketingUser, req.body || {});
      res.status(204).send();
    } catch (e) {
      const code = e.statusCode || 500;
      if (code >= 400 && code < 500) {
        console.warn("[gps-ingest attendant-ping]", req.ticketingUser?.sub, e.message);
      }
      res.status(code >= 400 && code < 600 ? code : 500).json({ error: e.message });
    }
  });

  /** Alias for attendant-ping — same body and auth (product docs: /api/live-location). */
  router.post("/live-location", requireTicketIssuerJwt, async (req, res) => {
    try {
      await ingestAttendantGps(io, broadcastLocationUpdate, req.ticketingUser, req.body || {});
      res.status(204).send();
    } catch (e) {
      const code = e.statusCode || 500;
      if (code >= 400 && code < 500) {
        console.warn("[gps-ingest live-location]", req.ticketingUser?.sub, e.message);
      }
      res.status(code >= 400 && code < 600 ? code : 500).json({ error: e.message });
    }
  });

  /**
   * Store-and-forward: apply queued points in order (same fields as live-location + optional clientRecordedAt).
   * Body: { points: [ { latitude, longitude, ... }, ... ] } — max 40 per request.
   */
  router.post("/live-location/batch", requireTicketIssuerJwt, async (req, res) => {
    const pts = req.body?.points;
    if (!Array.isArray(pts) || pts.length === 0) {
      return res.status(400).json({ error: "points array required" });
    }
    const cap = Math.min(pts.length, 40);
    try {
      for (let i = 0; i < cap; i++) {
        await ingestAttendantGps(io, broadcastLocationUpdate, req.ticketingUser, pts[i] || {});
      }
      res.json({ ok: true, applied: cap });
    } catch (e) {
      const code = e.statusCode || 500;
      if (code >= 400 && code < 500) {
        console.warn("[gps-ingest live-location/batch]", req.ticketingUser?.sub, e.message);
      }
      res.status(code >= 400 && code < 600 ? code : 500).json({ error: e.message });
    }
  });

  /**
   * Operator JWT: acknowledge a new trip segment after automatic route flip (optional analytics / UX).
   */
  router.post("/trip-segment/ack", requireTicketIssuerJwt, async (req, res) => {
    const q = buildOperatorBusQuery(req.ticketingUser?.sub);
    if (!q) {
      return res.status(400).json({ error: "Could not resolve operator id from token" });
    }
    try {
      const b = await Bus.findOne(q).select("busId").lean();
      if (!b?.busId) {
        return res.status(403).json({ error: "No bus assignment for this operator" });
      }
      res.status(204).send();
    } catch (e) {
      res.status(500).json({ error: e.message });
    }
  });

  /**
   * Operator JWT: drop this attendant's bus from live map (gps_logs) + notify admins.
   * Use on sign-out / end shift so View Location does not show a stale "active" pin for minutes.
   */
  router.post("/live-session/end", requireTicketIssuerJwt, async (req, res) => {
    try {
      await clearAttendantLiveSession(io, broadcastBusAttendantOffline, req.ticketingUser);
      res.status(204).send();
    } catch (e) {
      const code = e.statusCode || 500;
      console.warn("[gps live-session/end]", req.ticketingUser?.sub, e.message);
      res.status(code >= 400 && code < 600 ? code : 500).json({ error: e.message });
    }
  });

  /**
   * Operator JWT: SOS — GPS + assigned bus to Command Center.
   * Body: { latitude, longitude, level?: 'normal'|'medium'|'emergency', note?: string }
   */
  router.post("/attendant-sos", requireTicketIssuerJwt, async (req, res) => {
    const q = buildOperatorBusQuery(req.ticketingUser?.sub);
    if (!q) {
      return res.status(400).json({ error: "Could not resolve operator id from token" });
    }
    const { latitude, longitude } = req.body || {};
    if (!isValidLatLng(latitude, longitude)) {
      return res.status(400).json({ error: "latitude and longitude are required" });
    }
    const rawLevel = String(req.body?.level ?? req.body?.alertLevel ?? "emergency")
      .trim()
      .toLowerCase();
    const level = ["normal", "medium", "emergency"].includes(rawLevel) ? rawLevel : "emergency";
    const note = req.body?.note != null ? String(req.body.note).trim().slice(0, 2000) : "";
    const levelLabel = { normal: "Normal", medium: "Medium", emergency: "Emergency" }[level];
    const severity = { normal: "info", medium: "warning", emergency: "critical" }[level];
    const priority = { normal: "low", medium: "medium", emergency: "high" }[level];
    try {
      const b = await Bus.findOne(q)
        .populate("driverId", "firstName lastName")
        .select("busId busNumber plateNumber route")
        .lean();
      if (!b?.busId) {
        return res.status(403).json({ error: "No bus assignment for this operator" });
      }
      const busId = String(b.busId);
      const busNumberDisplay =
        b.busNumber != null && String(b.busNumber).trim() ? String(b.busNumber).trim() : busId;
      const plate = b.plateNumber != null ? String(b.plateNumber) : "—";
      let driverDisplayName = "—";
      if (b.driverId && typeof b.driverId === "object" && b.driverId.firstName != null) {
        driverDisplayName = `${String(b.driverId.firstName || "").trim()} ${String(b.driverId.lastName || "").trim()}`.trim() || "—";
      }
      const attendantEmail = req.ticketingUser?.email != null ? String(req.ticketingUser.email).trim() : null;
      const attendantDisplayName = attendantEmail || "Attendant";
      const noteSuffix = note ? ` — ${note}` : "";
      const message = `SOS (${levelLabel}) — Attendant alert | Bus ${busId} | Plate ${plate} | Driver ${driverDisplayName}${noteSuffix}`;
      const doc = await SecurityLog.create({
        type: "attendant_sos",
        busId,
        message,
        severity,
        latitude: Number(latitude),
        longitude: Number(longitude),
        assignedRoute: b.route != null ? String(b.route) : null,
        source: "attendant_app",
        attendantDisplayName,
        attendantEmail,
        driverDisplayName,
        plateNumber: plate !== "—" ? plate : null,
      });
      const alertPayload = {
        kind: "sos",
        id: String(doc._id),
        busId,
        plateNumber: plate,
        driverName: driverDisplayName,
        attendantName: attendantDisplayName,
        attendantEmail,
        latitude: Number(latitude),
        longitude: Number(longitude),
        assignedRoute: b.route != null ? String(b.route) : null,
        severity,
        priority,
        level,
        note: note || null,
        message,
        createdAt: doc.createdAt.toISOString(),
      };
      broadcastCommandAlert(io, alertPayload);
      let notified = { email: "error", sms: "error" };
      try {
        notified = await notifyAdminsOfSos({
          levelLabel,
          message,
          busId,
          busNumber: busNumberDisplay,
          plate,
          latitude: Number(latitude),
          longitude: Number(longitude),
          docId: String(doc._id),
          createdAtIso: doc.createdAt.toISOString(),
          attendantDisplayName,
          note: note || null,
        });
      } catch (err) {
        console.warn("[attendant-sos] admin email/SMS notify:", err.message || err);
      }
      res.status(201).json({ ok: true, id: String(doc._id), notified });
    } catch (e) {
      res.status(500).json({ error: e.message });
    }
  });

  /**
   * Operator JWT: quick incident report (accident / mechanical / traffic).
   * Body: { category, latitude, longitude, note? }
   */
  router.post("/attendant-incident", requireTicketIssuerJwt, async (req, res) => {
    const q = buildOperatorBusQuery(req.ticketingUser?.sub);
    if (!q) {
      return res.status(400).json({ error: "Could not resolve operator id from token" });
    }
    const { latitude, longitude, note } = req.body || {};
    let category = String(req.body?.category || "").trim().toLowerCase();
    const allowed = new Set(["accident", "mechanical", "traffic"]);
    if (!allowed.has(category)) {
      return res.status(400).json({ error: "category must be accident, mechanical, or traffic" });
    }
    if (!isValidLatLng(latitude, longitude)) {
      return res.status(400).json({ error: "latitude and longitude are required" });
    }
    try {
      const b = await Bus.findOne(q).select("busId plateNumber route").lean();
      if (!b?.busId) {
        return res.status(403).json({ error: "No bus assignment for this operator" });
      }
      const busId = String(b.busId);
      const plate = b.plateNumber != null ? String(b.plateNumber) : "—";
      const noteStr = note != null && String(note).trim() ? String(note).trim() : "";
      const message = `Incident report (${category}) — Bus ${busId} | Plate ${plate}${noteStr ? ` | ${noteStr}` : ""}`;
      const doc = await SecurityLog.create({
        type: "attendant_incident",
        busId,
        message,
        severity: "warning",
        latitude: Number(latitude),
        longitude: Number(longitude),
        assignedRoute: b.route != null ? String(b.route) : null,
        source: "attendant_app",
        category,
        note: noteStr || null,
      });
      const alertPayload = {
        kind: "incident",
        id: String(doc._id),
        category,
        busId,
        plateNumber: plate,
        latitude: Number(latitude),
        longitude: Number(longitude),
        message,
        createdAt: doc.createdAt.toISOString(),
      };
      broadcastCommandAlert(io, alertPayload);
      res.status(201).json({ ok: true, id: String(doc._id) });
    } catch (e) {
      res.status(500).json({ error: e.message });
    }
  });

  /** Latest positions for admin / passenger maps */
  /**
   * Admin: per-bus GPS source arbitration status (active source, Active/Stale/Fallback/Recovering,
   * last valid fix per source, last switch event) + SMS gateway health. All values come from the
   * live in-memory arbiter / gateway receiver state of THIS server process — nothing defaulted.
   * Registered before "/:id" so the path is not captured as a bus id.
   */
  router.get("/gps-source-status", requireAdminJwt, async (_req, res) => {
    try {
      const now = Date.now();
      const fleet = await Bus.find({}).select("busId busNumber").lean();
      const ids = new Set(fleet.map((b) => String(b.busId)));
      for (const id of listBusIds()) ids.add(String(id));
      const buses = Array.from(ids)
        .sort()
        .map((busId) => ({ busId, ...getSourceStatus(busId, now) }));
      res.json({ generatedAt: new Date(now).toISOString(), buses, smsGateway: getSmsGatewayStatus(now) });
    } catch (e) {
      res.status(500).json({ error: e.message || "gps source status failed" });
    }
  });

  /**
   * The LILYGO hardware device's own backup status, judged independently of whichever source is
   * currently published/active (staff phone vs hardware) — a bus can be live via the attendant
   * phone while its hardware backup is simultaneously lost, or vice versa. Based on the raw
   * hardwareRecordedAt/smsRecordedAt fix times already stored per bus (see services/attendantGpsIngest.js),
   * never on a synthesized value: "unknown" means this device has never sent anything at all.
   */
  function hardwareBackupStatusFromDoc(doc) {
    const hwMs = doc?.hardwareRecordedAt ? new Date(doc.hardwareRecordedAt).getTime() : NaN;
    const smsMs = doc?.smsRecordedAt ? new Date(doc.smsRecordedAt).getTime() : NaN;
    const latestMs = Math.max(
      Number.isFinite(hwMs) ? hwMs : -Infinity,
      Number.isFinite(smsMs) ? smsMs : -Infinity
    );
    if (!Number.isFinite(latestMs)) return "unknown";
    return Date.now() - latestMs <= GPS_OFFLINE_THRESHOLD_MS ? "active" : "signal_lost";
  }

  router.get("/live", async (_req, res) => {
    try {
      const portal = await getPortalSettingsLean().catch(() => null);
      if (portal && portal.operationsDeckLive === false) {
        return res.json({ items: [] });
      }
      const inactiveRows = await Bus.find({ status: "Inactive" })
        .select("busId")
        .lean()
        .catch(() => []);
      const inactiveBusIds = new Set(
        (inactiveRows || []).map((r) => String(r.busId || "").trim()).filter(Boolean)
      );
      const settings = await getPortalSettingsLean().catch(() => null);
      const delayThreshold = [8, 10, 12].includes(Number(settings?.delayThresholdMinutes))
        ? Number(settings.delayThresholdMinutes)
        : 10;
      
      // Batch fetch bus data for all GPS logs
      const logs = await GpsLog.find().sort({ busId: 1 }).lean();
      const busIds = [...new Set(logs.map(l => String(l.busId || "").trim()).filter(Boolean))];
      const busDataMap = new Map();
      
      if (busIds.length > 0) {
        const buses = await Bus.find({ busId: { $in: busIds } })
          .select("busId seatCapacity currentOccupancy route")
          .lean()
          .catch(() => []);
        for (const bus of buses) {
          busDataMap.set(String(bus.busId).trim(), bus);
        }
      }
      
      const items = await Promise.all(
        logs.map(async (doc) => {
          const terminal = await resolveNextTerminalForBus(String(doc.busId)).catch(() => null);
          const busData = busDataMap.get(String(doc.busId || "").trim());
          
          let etaMinutes = null;
          let trafficSource = "unavailable";
          let confidence = "UNKNOWN";
          if (
            terminal &&
            Number.isFinite(Number(doc.latitude)) &&
            Number.isFinite(Number(doc.longitude))
          ) {
            try {
              const etaResult = await getAdvancedEtaMinutes({
                lat1: Number(doc.latitude),
                lon1: Number(doc.longitude),
                lat2: Number(terminal.latitude),
                lon2: Number(terminal.longitude),
                speedKph: Number(doc.speedKph),
                busId: String(doc.busId),
                passengerCount: busData?.currentOccupancy || 0,
                seatCapacity: busData?.seatCapacity || 50,
                currentLocation: busData?.route || "In Transit",
                nextLocation: terminal.name || "Terminal",
                stops: [],
              });
              etaMinutes = etaResult.etaMinutes;
              trafficSource = etaResult.trafficSource;
              confidence = etaResult.confidence;
            } catch (err) {
              // Fallback to simple ETA if advanced calculation fails
              etaMinutes = getFreeEtaMinutes(
                Number(doc.latitude),
                Number(doc.longitude),
                Number(terminal.latitude),
                Number(terminal.longitude),
                Number(doc.speedKph)
              );
            }
          }
          
          const recordedAtMs = doc.recordedAt ? new Date(doc.recordedAt).getTime() : NaN;
          const ageMs = Number.isFinite(recordedAtMs) ? Date.now() - recordedAtMs : null;
          const status = gpsStatusFromAgeMs(ageMs);
          const gpsFreshness = gpsFreshnessFromAgeMs(ageMs);
          const docSource = doc.source != null ? String(doc.source) : "staff";
          const gpsSource =
            status === "offline"
              ? "none"
              : docSource === "hardware"
                ? "lilygo"
                : docSource === "hardware_sms"
                  ? "lilygo_sms"
                  : "phone";
          const gpsSourceState = deriveGpsSourceState(docSource, ageMs);

          // Same congestion/delay engine the Socket.IO ingest path uses (services/congestionEngine.js,
          // services/delayClassifier.js) — one shared computation instead of two divergent heuristics.
          const congestion =
            gpsFreshness === "stale" || gpsFreshness === "offline"
              ? { status: "unavailable", reason: "GPS stale" }
              : await computeBusCongestion({
                  busId: String(doc.busId),
                  latitude: Number(doc.latitude),
                  longitude: Number(doc.longitude),
                  speedKph: doc.speedKph,
                }).catch(() => ({ status: "unavailable", reason: "Congestion engine error" }));
          const delay =
            gpsFreshness === "stale" || gpsFreshness === "offline"
              ? { tier: "GPS_STALE", delayMinutes: null, reason: null, congestionLevel: null }
              : await classifyDelay({
                  busId: String(doc.busId),
                  gpsFreshness,
                  latitude: Number(doc.latitude),
                  longitude: Number(doc.longitude),
                  speedKph: doc.speedKph,
                  congestion,
                }).catch(() => ({ tier: "UNKNOWN", delayMinutes: null, reason: "Delay reason unavailable", congestionLevel: null }));

          // Raw device GPS drifts off the road centerline (satellite geometry, foliage,
          // mountainous terrain). Prefer snapping onto the bus's own assigned corridor
          // polyline — the same highway line the map already draws for that bus's route —
          // over a generic "nearest any road" match, which can land on an unrelated nearby
          // track. Cap how far we'll drag a fix so a bad reading doesn't jump onto the wrong road.
          let displayLat = Number(doc.latitude);
          let displayLon = Number(doc.longitude);
          if (Number.isFinite(displayLat) && Number.isFinite(displayLon)) {
            const polyline = await getCorridorPolylineForBus(String(doc.busId)).catch(() => null);
            const onCorridor = polyline ? nearestPointOnPolyline(displayLat, displayLon, polyline) : null;
            if (onCorridor && onCorridor.distanceMeters <= 400) {
              displayLat = onCorridor.latitude;
              displayLon = onCorridor.longitude;
            } else {
              const snapped = await snapGpsToRoad(displayLat, displayLon).catch(() => null);
              if (snapped && Number.isFinite(snapped.snappedDistance) && snapped.snappedDistance <= 200) {
                displayLat = snapped.latitude;
                displayLon = snapped.longitude;
              }
            }
          }

          return {
          busId: String(doc.busId),
          latitude: displayLat,
          longitude: displayLon,
          speedKph: doc.speedKph != null ? Number(doc.speedKph) : null,
          heading: doc.heading != null ? Number(doc.heading) : null,
          signal:
            doc.signal != null && ["strong", "weak", "offline"].includes(String(doc.signal))
              ? String(doc.signal)
              : null,
          source: docSource,
          sourceFlag: docSource === "hardware" ? "hardware" : docSource === "hardware_sms" ? "hardware_sms" : "mobile",
          /** Live status classification (online/unstable/offline) and phone/lilygo/lilygo_sms/none
           * label — see config/gpsThresholds.js for the configurable cutoffs. */
          status,
          /** Real LIVE/RECENT/STALE/OFFLINE tiers — see config/gpsThresholds.js. */
          gpsFreshness,
          gpsSource,
          /** STAFF | HARDWARE_MOBILE | HARDWARE_SMS | NO_SIGNAL — see gpsSourceArbiter.deriveGpsSourceState. */
          gpsSourceState,
          /** "active" | "signal_lost" | "unknown" — the LILYGO device's own backup status,
           *  independent of whichever source (staff vs hardware) is currently published. */
          hardwareStatus: hardwareBackupStatusFromDoc(doc),
          deviceId: doc.deviceId != null ? String(doc.deviceId) : null,
          cellularConnected: doc.cellularConnected != null ? Boolean(doc.cellularConnected) : null,
          gpsFixAcquired: doc.gpsFixAcquired != null ? Boolean(doc.gpsFixAcquired) : null,
          telemetryStatus: doc.telemetryStatus != null ? String(doc.telemetryStatus) : null,
          smsFallbackStatus: doc.smsFallbackStatus != null ? String(doc.smsFallbackStatus) : null,
          lastGpsFixAt: doc.lastGpsFixAt ? new Date(doc.lastGpsFixAt).toISOString() : null,
          lastTelemetryAt: doc.lastTelemetryAt ? new Date(doc.lastTelemetryAt).toISOString() : null,
          lastSmsAt: doc.lastSmsAt ? new Date(doc.lastSmsAt).toISOString() : null,
          smsGpsIntervalMs: SMS_GPS_INTERVAL_MS,
          net: doc.network != null ? String(doc.network) : null,
          signalStrength:
            doc.signalStrength != null && Number.isFinite(Number(doc.signalStrength))
              ? Number(doc.signalStrength)
              : null,
          voltage: doc.voltage != null && Number.isFinite(Number(doc.voltage)) ? Number(doc.voltage) : null,
          etaMinutes: etaMinutes != null ? Math.max(1, Math.round(etaMinutes)) : null,
          etaTargetIso:
            etaMinutes != null ? new Date(Date.now() + Number(etaMinutes) * 60_000).toISOString() : null,
          nextTerminal: terminal?.name || null,
          trafficDelay: delay.tier === "MODERATE_DELAY" || delay.tier === "SEVERE_DELAY",
          delayThresholdMinutes: delayThreshold,
          congestion,
          delay,
          // Additive — see services/trafficProviders/ and services/trafficConfidence.js.
          trafficSource,
          confidence,
          recordedAt: doc.recordedAt ? new Date(doc.recordedAt).toISOString() : new Date().toISOString(),
          };
        })
      );
      const filtered = items.filter(
        (x) =>
          Number.isFinite(x.latitude) &&
          Number.isFinite(x.longitude) &&
          !inactiveBusIds.has(String(x.busId || "").trim())
      );
      res.json({ items: filtered });
    } catch (e) {
      res.status(500).json({ error: e.message });
    }
  });

  /**
   * Admin-only: write one GPS sample (same as device ping) to verify map + /api/buses/live.
   * Body: { latitude, longitude, busId? } — busId defaults to lexicographically first fleet bus.
   */
  router.post("/admin/test-gps", requireAdminJwt, async (req, res) => {
    try {
      const body = req.body || {};
      let busId = body.busId != null ? String(body.busId).trim() : "";
      const { latitude, longitude } = body;
      if (latitude === undefined || longitude === undefined) {
        return res.status(400).json({ error: "latitude and longitude required" });
      }
      if (!busId) {
        const first = await Bus.findOne().sort({ busId: 1 }).select("busId").lean();
        if (!first?.busId) {
          return res.status(400).json({ error: "No buses in fleet registry" });
        }
        busId = String(first.busId);
      } else {
        const exists = await Bus.findOne({ busId }).select("_id").lean();
        if (!exists) {
          return res.status(404).json({ error: "Unknown busId" });
        }
      }
      await ingestDeviceGps(io, broadcastLocationUpdate, busId, { latitude, longitude });
      res.json({ ok: true, busId });
    } catch (e) {
      const code = e.statusCode || 500;
      res.status(code >= 400 && code < 600 ? code : 500).json({ error: e.message });
    }
  });

  router.get("/", requireAdminJwt, async (_req, res) => {
    try {
      const buses = await Bus.find()
        .populate("driverId", "firstName lastName driverId licenseNumber")
        .populate("operatorPortalUserId", "firstName lastName email")
        .sort({ busId: 1 })
        .lean();
      res.json({ items: buses.map(mapBus) });
    } catch (e) {
      res.status(500).json({ error: e.message });
    }
  });

  router.get("/:id", requireAdminJwt, async (req, res) => {
    const raw = decodeURIComponent(String(req.params.id || "").trim());
    if (!raw) {
      return res.status(400).json({ error: "Invalid id" });
    }
    try {
      let b = null;
      if (mongoose.isValidObjectId(raw)) {
        b = await Bus.findById(raw)
          .populate("driverId", "firstName lastName driverId licenseNumber")
          .populate("operatorPortalUserId", "firstName lastName email")
          .lean();
      }
      if (!b) {
        b = await Bus.findOne({ busId: raw })
          .populate("driverId", "firstName lastName driverId licenseNumber")
          .populate("operatorPortalUserId", "firstName lastName email")
          .lean();
      }
      const out = mapBus(b);
      if (!out) return res.status(404).json({ error: "Not found" });
      const latestGps = await GpsLog.findOne({ busId: String(out.busId) }).sort({ recordedAt: -1 }).lean();
      const latestGpsDto =
        latestGps && Number.isFinite(Number(latestGps.latitude)) && Number.isFinite(Number(latestGps.longitude))
          ? {
              latitude: Number(latestGps.latitude),
              longitude: Number(latestGps.longitude),
              speedKph: latestGps.speedKph != null ? Number(latestGps.speedKph) : null,
              heading: latestGps.heading != null ? Number(latestGps.heading) : null,
              recordedAt: latestGps.recordedAt ? new Date(latestGps.recordedAt).toISOString() : null,
            }
          : null;
      res.json({ ...out, latestGps: latestGpsDto });
    } catch (e) {
      res.status(500).json({ error: e.message });
    }
  });

  /**
   * Recent real congestion readings for this bus's corridor, one per recent GPS sample (not
   * fabricated segments) — feeds CorridorTrafficLoadBar on the bus detail page. Maps the
   * congestion engine's 5 tiers onto that component's 4-tier vocabulary:
   * FREE_FLOW→clear, MODERATE→light, SLOW/HEAVY→heavy, SEVERE→critical.
   */
  router.get("/:id/congestion-history", requireAdminJwt, async (req, res) => {
    try {
      const busId = decodeURIComponent(String(req.params.id || "").trim());
      if (!busId) return res.status(400).json({ error: "Invalid id" });
      const samples = await GpsHistory.find({ busId })
        .sort({ recordedAt: -1 })
        .limit(12)
        .select("latitude longitude speedKph recordedAt")
        .lean();
      const ordered = samples.reverse(); // oldest -> newest, left-to-right on the bar
      const segments = [];
      for (const s of ordered) {
        const result = await computeBusCongestion({
          busId,
          latitude: Number(s.latitude),
          longitude: Number(s.longitude),
          speedKph: s.speedKph,
        }).catch(() => ({ status: "unavailable" }));
        if (result.status !== "ok") continue;
        const level =
          result.level === "FREE_FLOW"
            ? "clear"
            : result.level === "MODERATE"
              ? "light"
              : result.level === "SEVERE"
                ? "critical"
                : "heavy";
        segments.push(level);
      }
      res.json({ segments });
    } catch (e) {
      res.status(500).json({ error: e.message || "Could not load congestion history" });
    }
  });

  /**
   * Revenue for one bus, dynamically aggregated from issued_ticket_records — never hardcoded.
   * Query: `period` (today|7d|30d|all, default all) OR explicit `from`/`to` (YYYY-MM-DD, Manila
   * calendar dates, inclusive). Explicit from/to wins over `period` when both are present.
   */
  router.get("/:id/revenue", requireAdminJwt, async (req, res) => {
    const raw = decodeURIComponent(String(req.params.id || "").trim());
    if (!raw) return res.status(400).json({ error: "Invalid id" });
    try {
      let b = null;
      if (mongoose.isValidObjectId(raw)) {
        b = await Bus.findById(raw).select("busId busNumber").lean();
      }
      if (!b) {
        b = await Bus.findOne({ busId: raw }).select("busId busNumber").lean();
      }
      if (!b) return res.status(404).json({ error: "Not found" });
      const busLabel = (b.busNumber || b.busId || "").trim();

      let from = typeof req.query.from === "string" ? req.query.from.trim() : "";
      let to = typeof req.query.to === "string" ? req.query.to.trim() : "";
      if (from && !YMD_RE.test(from)) return res.status(400).json({ error: "Invalid 'from' date (expected YYYY-MM-DD)" });
      if (to && !YMD_RE.test(to)) return res.status(400).json({ error: "Invalid 'to' date (expected YYYY-MM-DD)" });

      if (!from && !to) {
        const period = String(req.query.period || "all");
        const todayYmd = manilaTodayYmd();
        if (period === "today") {
          from = todayYmd;
          to = todayYmd;
        } else if (period === "7d") {
          from = addDaysYmd(todayYmd, -6);
          to = todayYmd;
        } else if (period === "30d") {
          from = addDaysYmd(todayYmd, -29);
          to = todayYmd;
        }
        // period === "all" (or unrecognized) → leave from/to empty → no date bound
      } else {
        if (from && !to) to = from;
        if (to && !from) from = to;
        if (from > to) {
          const t = from;
          from = to;
          to = t;
        }
      }

      const match = { busNumber: busLabel };
      if (from && to) {
        match.createdAt = { $gte: manilaDayStartUtc(from), $lte: manilaDayEndUtc(to) };
      }

      const agg = await IssuedTicketRecord.aggregate([
        { $match: match },
        { $group: { _id: null, revenue: { $sum: "$fare" }, ticketCount: { $sum: 1 } } },
      ]);
      const revenue = agg[0]?.revenue ?? 0;
      const ticketCount = agg[0]?.ticketCount ?? 0;

      res.json({
        busId: b.busId,
        busNumber: busLabel,
        from: from || null,
        to: to || null,
        revenue,
        ticketCount,
      });
    } catch (e) {
      res.status(500).json({ error: e.message || "Could not compute revenue" });
    }
  });

  /**
   * Partial update: any of `operatorId`, `route`, `driverId` (each optional).
   * - operatorId: string | null — numeric MySQL attendant id, Mongo PortalUser ObjectId, or null to unassign
   * - route: string | null — corridor label
   * - driverId: string | null — Mongo Driver ObjectId or null to unassign
   */
  router.patch("/:id", requireAdminJwt, async (req, res) => {
    if (!mongoose.isValidObjectId(req.params.id)) {
      return res.status(400).json({ error: "Invalid id" });
    }
    const body = req.body || {};
    const hasOp = body.operatorId !== undefined;
    const hasRoute = body.route !== undefined;
    const hasDriver = body.driverId !== undefined;
    const hasStatus = body.status !== undefined;
    const hasPlate = body.plateNumber !== undefined;
    const hasSeats = body.seatCapacity !== undefined;
    if (!hasOp && !hasRoute && !hasDriver && !hasStatus && !hasPlate && !hasSeats) {
      return res.status(400).json({ error: "Send operatorId, route, driverId, status, plateNumber, and/or seatCapacity" });
    }

    const $set = { lastUpdated: new Date() };

    if (hasOp) {
      let opMysqlId = null;
      let opPortalUserId = null;
      if (body.operatorId != null) {
        const operatorIdStr = String(body.operatorId).trim();
        if (!operatorIdStr) {
          return res.status(400).json({ error: "operatorId cannot be empty" });
        }
        const hasNumericOperatorId = /^\d+$/.test(operatorIdStr);
        const hasPortalUserId = mongoose.isValidObjectId(operatorIdStr);
        if (hasNumericOperatorId) {
          const parsed = Number(operatorIdStr);
          if (!Number.isFinite(parsed) || parsed < 1) {
            return res.status(400).json({ error: "operatorId must be a positive numeric attendant id" });
          }
          opMysqlId = parsed;
        } else if (hasPortalUserId) {
          opPortalUserId = new mongoose.Types.ObjectId(operatorIdStr);
        } else {
          return res.status(400).json({
            error: "operatorId must be a positive numeric MySQL attendant id or a valid MongoDB PortalUser id",
          });
        }
      }
      $set.operatorMysqlId = opMysqlId;
      $set.operatorPortalUserId = opPortalUserId;
    }

    if (hasRoute) {
      $set.route =
        body.route == null || String(body.route).trim() === "" ? null : String(body.route).trim();
    }

    if (hasDriver) {
      if (body.driverId == null || body.driverId === "") {
        $set.driverId = null;
      } else if (mongoose.isValidObjectId(String(body.driverId))) {
        $set.driverId = new mongoose.Types.ObjectId(String(body.driverId));
      } else {
        return res.status(400).json({ error: "driverId must be a valid MongoDB driver id or null" });
      }
    }

    if (hasStatus) {
      const st = String(body.status || "").trim();
      if (!["Active", "Maintenance", "Inactive"].includes(st)) {
        return res.status(400).json({ error: "status must be Active, Maintenance, or Inactive" });
      }
      $set.status = st;
    }

    if (hasPlate) {
      const p = body.plateNumber == null ? "" : String(body.plateNumber).trim();
      $set.plateNumber = p ? p : "—";
    }

    if (hasSeats) {
      const n = Number(body.seatCapacity);
      if (!Number.isFinite(n) || n < 1 || n > 300) {
        return res.status(400).json({ error: "seatCapacity must be between 1 and 300" });
      }
      $set.seatCapacity = Math.round(n);
    }

    try {
      const before = hasOp
        ? await Bus.findById(req.params.id).select("busId busNumber operatorMysqlId operatorPortalUserId").lean()
        : null;

      const doc = await Bus.findByIdAndUpdate(req.params.id, { $set }, { new: true })
        .populate("driverId", "firstName lastName driverId licenseNumber")
        .lean();
      const out = mapBus(doc);
      if (!out) return res.status(404).json({ error: "Not found" });

      if (hasOp && before) {
        await recordAssignmentChange({
          busId: before.busId,
          busNumber: before.busNumber,
          oldOperatorPortalUserId: before.operatorPortalUserId,
          oldOperatorMysqlId: before.operatorMysqlId,
          newOperatorPortalUserId: $set.operatorPortalUserId,
          newOperatorMysqlId: $set.operatorMysqlId,
        }).catch((e) => console.warn("[buses] recordAssignmentChange:", e.message || e));
      }

      res.json(out);
    } catch (e) {
      res.status(500).json({ error: e.message });
    }
  });

  /**
   * Permanently remove bus from registry and clear GPS rows for this busId.
   * Does not delete MySQL ticket history (if any).
   */
  router.delete("/:id", requireAdminJwt, async (req, res) => {
    if (!mongoose.isValidObjectId(req.params.id)) {
      return res.status(400).json({ error: "Invalid id" });
    }
    try {
      const doc = await Bus.findById(req.params.id).lean();
      if (!doc) return res.status(404).json({ error: "Not found" });
      const resolvedBusId = String(doc.busId || "").trim();
      await GpsLog.deleteMany({ busId: resolvedBusId }).catch(() => {});
      await GpsHistory.deleteMany({ busId: resolvedBusId }).catch(() => {});
      await closeOpenAssignmentsForBus(resolvedBusId).catch(() => {});
      await Bus.deleteOne({ _id: req.params.id });
      res.json({ ok: true, deletedId: String(req.params.id), busId: resolvedBusId });
    } catch (e) {
      res.status(500).json({ error: e.message || "Delete failed" });
    }
  });

  router.post("/", requireAdminJwt, async (req, res) => {
    const { busNumber, imei, operatorId, driverId, route, plateNumber, seatCapacity, strictPickup } = req.body || {};
    const idNorm = normalizeBusId(busNumber);
    if (!idNorm) {
      return res.status(400).json({ error: "busNumber is required" });
    }
    const imeiStr = imei != null ? String(imei).replace(/\D/g, "") : "";
    if (!IMEI_RE.test(imeiStr)) {
      return res.status(400).json({ error: "imei must be exactly 15 digits" });
    }
    const operatorIdStr = operatorId != null ? String(operatorId).trim() : "";
    const hasNumericOperatorId = /^\d+$/.test(operatorIdStr);
    const hasPortalUserId = mongoose.isValidObjectId(operatorIdStr);
    let opMysqlId = null;
    let opPortalUserId = null;
    if (operatorIdStr && hasNumericOperatorId) {
      const parsed = Number(operatorIdStr);
      if (!Number.isFinite(parsed) || parsed < 1) {
        return res.status(400).json({ error: "operatorId must be a positive numeric attendant id" });
      }
      opMysqlId = parsed;
    } else if (operatorIdStr && hasPortalUserId) {
      opPortalUserId = new mongoose.Types.ObjectId(operatorIdStr);
    } else {
      return res.status(400).json({ error: "operatorId must be either a positive numeric MySQL attendant id or a valid MongoDB PortalUser id" });
    }
    if (!driverId || !mongoose.isValidObjectId(String(driverId))) {
      return res.status(400).json({ error: "driverId must be a valid MongoDB driver id" });
    }
    const routeStr = String(route || "").trim();
    if (!routeStr) {
      return res.status(400).json({ error: "route is required" });
    }

    let seats = 50;
    if (seatCapacity !== undefined && seatCapacity !== null && seatCapacity !== "") {
      const n = Number(seatCapacity);
      if (!Number.isFinite(n) || n < 1 || n > 300) {
        return res.status(400).json({ error: "seatCapacity must be between 1 and 300" });
      }
      seats = Math.round(n);
    }

    try {
      const doc = await Bus.create({
        busId: idNorm,
        busNumber: idNorm,
        plateNumber: plateNumber != null && String(plateNumber).trim() ? String(plateNumber).trim() : "—",
        seatCapacity: seats,
        imei: imeiStr,
        operatorMysqlId: opMysqlId,
        operatorPortalUserId: opPortalUserId,
        driverId: new mongoose.Types.ObjectId(String(driverId)),
        route: routeStr,
        strictPickup: strictPickup === true,
        status: "Active",
        healthStatus: "Good",
        ticketsIssued: 0,
        lastUpdated: new Date(),
      });
      await recordAssignmentChange({
        busId: idNorm,
        busNumber: idNorm,
        oldOperatorPortalUserId: null,
        oldOperatorMysqlId: null,
        newOperatorPortalUserId: opPortalUserId,
        newOperatorMysqlId: opMysqlId,
      }).catch((e) => console.warn("[buses] recordAssignmentChange (create):", e.message || e));
      res.status(201).json(mapBus(doc.toObject()));
    } catch (e) {
      if (e.code === 11000) {
        const msg = String(e.message || "").includes("imei") ? "IMEI already registered" : "Bus number already exists";
        return res.status(409).json({ error: msg });
      }
      res.status(500).json({ error: e.message });
    }
  });

  /**
   * LilyGo / device ping — body: { busId?, imei?, latitude, longitude, speedKph?, heading? }
   * If imei is sent without busId, resolves bus by IMEI.
   * Optional header: x-device-secret matching DEVICE_INGEST_SECRET
   */
  router.post("/ping", deviceIngestLimiter, async (req, res) => {
    const body = normalizeHardwareLatLngBody(req.body || {});
    let { busId, imei, latitude, longitude, speedKph, heading } = body;
    if (latitude === undefined || longitude === undefined) {
      return res.status(400).json({ error: "latitude, longitude required (or lat, lng)" });
    }

    let resolvedBusId = busId != null ? String(busId).trim() : "";
    if (!resolvedBusId && imei != null) {
      const imeiClean = String(imei).replace(/\D/g, "");
      if (imeiClean.length === 15) {
        const b = await Bus.findOne({ imei: imeiClean }).select("busId").lean();
        if (b) resolvedBusId = b.busId;
      }
    }
    if (!resolvedBusId) {
      return res.status(400).json({ error: "busId or registered imei required" });
    }

    try {
      // Per-device credential (if presented) is authoritative and overrides whatever busId/imei
      // the body claimed — see services/deviceIngestAuth.js.
      const deviceVerifiedBusId = await authenticateDeviceIngest(req, resolvedBusId);
      if (deviceVerifiedBusId) resolvedBusId = deviceVerifiedBusId;
    } catch (authErr) {
      const code = authErr.statusCode || 401;
      return res.status(code).json({ error: authErr.message });
    }

    try {
      await ingestDeviceGps(io, broadcastLocationUpdate, resolvedBusId, body);
      res.status(204).send();
    } catch (e) {
      const code = e.statusCode || 500;
      res.status(code >= 400 && code < 600 ? code : 500).json({ error: e.message });
    }
  });

  /**
   * Hardware telemetry alias for LILYGO trackers.
   * Body: { bus_id, lat, lng, source:'hardware', net:'wifi'|'4g', signal_strength? }
   */
  router.post("/hardware-telemetry", deviceIngestLimiter, async (req, res) => {
    const body = normalizeHardwareLatLngBody(req.body || {});
    let busId = body.bus_id != null ? String(body.bus_id).trim() : body.busId != null ? String(body.busId).trim() : "";
    const imei = body.imei != null ? String(body.imei).replace(/\D/g, "") : "";
    const lat = body.lat ?? body.latitude;
    const lng = body.lng ?? body.longitude;
    if ((!busId && !imei) || lat === undefined || lng === undefined) {
      return res.status(400).json({ error: "bus_id or imei, plus lat and lng required" });
    }
    if (!busId && imei.length === 15) {
      try {
        const b = await Bus.findOne({ imei }).select("busId").lean();
        if (b?.busId) busId = String(b.busId).trim();
      } catch {
        /* ignore */
      }
    }
    if (!busId) {
      return res.status(404).json({ error: "Unknown IMEI (register this device in Fleet first)" });
    }
    try {
      const deviceVerifiedBusId = await authenticateDeviceIngest(req, busId);
      if (deviceVerifiedBusId) busId = deviceVerifiedBusId;
    } catch (authErr) {
      const code = authErr.statusCode || 401;
      return res.status(code).json({ error: authErr.message });
    }
    try {
      await ingestDeviceGps(io, broadcastLocationUpdate, busId, {
        latitude: lat,
        longitude: lng,
        speedKph: body.speedKph ?? body.speed ?? null,
        heading: body.heading ?? null,
        net: body.net ?? body.network ?? "unknown",
        signal_strength: body.signal_strength ?? body.signalStrength ?? body.rssi ?? null,
        voltage: body.voltage ?? body.vbat ?? body.batteryVoltage ?? null,
        recordedAt: body.recordedAt ?? null,
        deviceId: body.deviceId ?? null,
      });
      res.status(204).send();
    } catch (e) {
      const code = e.statusCode || 500;
      res.status(code >= 400 && code < 600 ? code : 500).json({ error: e.message || "hardware telemetry failed" });
    }
  });

  /**
   * LILYGO device-status heartbeat — separate from position ingestion (see
   * services/deviceStatusIngest.js). Body: { deviceId?, busId?, imei?, cellularConnected?,
   * gpsFixAcquired?, telemetryStatus?, smsFallbackStatus?, network?, signal_strength?, voltage? }.
   * Same auth as /ping and /hardware-telemetry.
   */
  router.post("/device-status", deviceIngestLimiter, async (req, res) => {
    const body = req.body || {};
    let busId = body.busId != null ? String(body.busId).trim() : body.bus_id != null ? String(body.bus_id).trim() : "";
    const imei = body.imei != null ? String(body.imei).replace(/\D/g, "") : "";
    if (!busId && imei.length === 15) {
      try {
        const b = await Bus.findOne({ imei }).select("busId").lean();
        if (b?.busId) busId = String(b.busId).trim();
      } catch {
        /* ignore */
      }
    }
    if (!busId) {
      return res.status(400).json({ error: "busId or registered imei required" });
    }
    try {
      const deviceVerifiedBusId = await authenticateDeviceIngest(req, busId);
      if (deviceVerifiedBusId) busId = deviceVerifiedBusId;
    } catch (authErr) {
      const code = authErr.statusCode || 401;
      return res.status(code).json({ error: authErr.message });
    }
    try {
      await ingestDeviceStatus({
        busId,
        deviceId: body.deviceId ?? null,
        cellularConnected: body.cellularConnected ?? null,
        gpsFixAcquired: body.gpsFixAcquired ?? null,
        telemetryStatus: body.telemetryStatus ?? null,
        smsFallbackStatus: body.smsFallbackStatus ?? null,
        network: body.network ?? body.net ?? null,
        signalStrength: body.signal_strength ?? body.signalStrength ?? body.rssi ?? null,
        voltage: body.voltage ?? body.vbat ?? body.batteryVoltage ?? null,
      });
      res.status(204).send();
    } catch (e) {
      const code = e.statusCode || 500;
      res.status(code >= 400 && code < 600 ? code : 500).json({ error: e.message || "device status ingest failed" });
    }
  });

  return router;
}

module.exports = { createBusesRouter };
