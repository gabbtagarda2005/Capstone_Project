/**
 * TC-SMA-07 / TC-SMA-08 regression coverage for the two attendant-submitted report endpoints:
 *   POST /api/buses/attendant-sos
 *   POST /api/buses/attendant-incident
 *
 * Exercises the real Express router (createBusesRouter) over real HTTP with a real JWT, against
 * the real database — not just the validation helper in isolation — so a regression in routing,
 * auth, or the Bus lookup would also be caught here. Creates one throwaway Bus fixture and deletes
 * it (plus any SecurityLog docs created by accepted requests) whether the suite passes or fails.
 *
 * Run: node --test tests/attendantReportValidation.test.js   (from Backend/Admin_Backend)
 */
require("dotenv").config();
const test = require("node:test");
const assert = require("node:assert/strict");
const http = require("node:http");
const express = require("express");
const jwt = require("jsonwebtoken");
const mongoose = require("mongoose");

// Importing the real router pulls in modules with their own background timers/sockets (rate
// limiter stores, DB driver monitors, etc.) that this single-file test has no handle on and
// doesn't need to keep alive — force exit shortly after the suite settles instead of hanging.
const _run = test("attendant SOS / incident coordinate + category validation", async (t) => {
  await mongoose.connect(process.env.MONGODB_URI || process.env.MONGO_URI, { serverSelectionTimeoutMS: 15_000 });
  const Bus = require("../models/Bus");
  const SecurityLog = require("../models/SecurityLog");
  require("../models/Driver"); // registered for the SOS route's .populate("driverId", ...)
  // Stub the real SMS/email notifier so this suite never pages an actual admin phone/inbox and
  // never leaves an outbound HTTP keep-alive socket open past the test run. routes/buses.js
  // requires this module by path, so overwriting the cache entry before that require is enough —
  // no production file is touched.
  const sosNotifyPath = require.resolve("../services/sosAdminNotify");
  require.cache[sosNotifyPath] = {
    id: sosNotifyPath,
    filename: sosNotifyPath,
    loaded: true,
    exports: { notifyAdminsOfSos: async () => ({ email: "skipped", sms: "skipped" }) },
  };
  const { createBusesRouter } = require("../routes/buses");

  const TEST_OPERATOR_MYSQL_ID = 900123987; // fake, test-only
  const TEST_BUS_ID = "TEST-BUS-SMA-VALIDATION";

  const ioStub = { to: () => ioStub, emit: () => {} };
  const app = express();
  app.use(express.json());
  app.use("/api/buses", createBusesRouter(ioStub));

  const server = http.createServer(app);
  await new Promise((resolve) => server.listen(0, resolve));
  const port = server.address().port;
  const base = `http://127.0.0.1:${port}/api/buses`;

  const token = jwt.sign(
    { sub: String(TEST_OPERATOR_MYSQL_ID), role: "busattendant", email: "test-sma@example.invalid" },
    process.env.JWT_SECRET,
    { algorithm: "HS256" },
  );
  const headers = {
    "Content-Type": "application/json",
    Authorization: `Bearer ${token}`,
  };

  async function post(path, body) {
    const res = await fetch(`${base}${path}`, { method: "POST", headers, body: JSON.stringify(body) });
    const json = await res.json().catch(() => ({}));
    return { status: res.status, json };
  }

  const createdLogIds = [];
  async function cleanup() {
    await Bus.deleteOne({ busId: TEST_BUS_ID }).catch(() => {});
    if (createdLogIds.length) {
      await SecurityLog.deleteMany({ _id: { $in: createdLogIds } }).catch(() => {});
    }
    await new Promise((resolve) => server.close(resolve));
    await mongoose.disconnect();
  }

  try {
    await Bus.create({
      busId: TEST_BUS_ID,
      plateNumber: "TEST-000",
      operatorMysqlId: TEST_OPERATOR_MYSQL_ID,
      route: "TEST ROUTE — DO NOT USE",
    });

    const badCoordCases = {
      "missing both": {},
      "missing longitude": { latitude: 8.15 },
      "null latitude": { latitude: null, longitude: 125.13 },
      "string coordinates": { latitude: "8.15", longitude: "125.13" },
      "out-of-range latitude": { latitude: 95, longitude: 125.13 },
      "out-of-range longitude": { latitude: 8.15, longitude: 200 },
      "(0,0) null island": { latitude: 0, longitude: 0 },
    };

    for (const [label, coords] of Object.entries(badCoordCases)) {
      await t.test(`attendant-sos rejects ${label}`, async () => {
        const countBefore = await SecurityLog.countDocuments({ busId: TEST_BUS_ID });
        const { status, json } = await post("/attendant-sos", { ...coords, level: "emergency" });
        assert.equal(status, 400);
        assert.equal(json.error, "latitude and longitude are required");
        const countAfter = await SecurityLog.countDocuments({ busId: TEST_BUS_ID });
        assert.equal(countAfter, countBefore, "must not create a SecurityLog record");
      });

      await t.test(`attendant-incident rejects ${label}`, async () => {
        const countBefore = await SecurityLog.countDocuments({ busId: TEST_BUS_ID });
        const { status, json } = await post("/attendant-incident", { ...coords, category: "accident" });
        assert.equal(status, 400);
        assert.equal(json.error, "latitude and longitude are required");
        const countAfter = await SecurityLog.countDocuments({ busId: TEST_BUS_ID });
        assert.equal(countAfter, countBefore, "must not create a SecurityLog record");
      });
    }

    await t.test("attendant-sos accepts valid coordinates", async () => {
      const { status, json } = await post("/attendant-sos", {
        latitude: 8.1477,
        longitude: 125.1324,
        level: "emergency",
      });
      assert.equal(status, 201, `expected 201, got ${status}: ${JSON.stringify(json)}`);
      assert.ok(json.id);
      createdLogIds.push(json.id);
    });

    await t.test("attendant-incident rejects an unsupported category", async () => {
      const countBefore = await SecurityLog.countDocuments({ busId: TEST_BUS_ID });
      const { status, json } = await post("/attendant-incident", {
        category: "weather",
        latitude: 8.1477,
        longitude: 125.1324,
      });
      assert.equal(status, 400);
      assert.equal(json.error, "category must be accident, mechanical, or traffic");
      const countAfter = await SecurityLog.countDocuments({ busId: TEST_BUS_ID });
      assert.equal(countAfter, countBefore, "must not create a SecurityLog record");
    });

    await t.test("attendant-incident rejects a missing category", async () => {
      const { status, json } = await post("/attendant-incident", {
        latitude: 8.1477,
        longitude: 125.1324,
      });
      assert.equal(status, 400);
      assert.equal(json.error, "category must be accident, mechanical, or traffic");
    });

    for (const category of ["accident", "mechanical", "traffic"]) {
      await t.test(`attendant-incident accepts category "${category}"`, async () => {
        const { status, json } = await post("/attendant-incident", {
          category,
          latitude: 8.1477,
          longitude: 125.1324,
        });
        assert.equal(status, 201);
        assert.ok(json.id);
        createdLogIds.push(json.id);
      });
    }
  } finally {
    await cleanup();
  }
});
_run.finally(() => setTimeout(() => process.exit(0), 300));
