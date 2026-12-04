/**
 * TC-TD-04 regression coverage: GET /api/dashboard/summary (BusAttendant Home tab) must surface
 * the attendant's scheduled departure time from the Schedule board (services/liveDispatchStore),
 * or null when there isn't one yet — never a substitute like the trip's creation time.
 *
 * Run: node --test tests/scheduledDeparture.test.js   (from Backend/Admin_Backend)
 */
require("dotenv").config();
const test = require("node:test");
const assert = require("node:assert/strict");
const http = require("node:http");
const express = require("express");
const jwt = require("jsonwebtoken");
const mongoose = require("mongoose");

const _run = test("GET /api/dashboard/summary scheduledDeparture", async (t) => {
  await mongoose.connect(process.env.MONGODB_URI || process.env.MONGO_URI, { serverSelectionTimeoutMS: 15_000 });
  const Bus = require("../models/Bus");
  const liveDispatchStore = require("../services/liveDispatchStore");
  const { createAttendantExtrasRouter } = require("../routes/attendantExtras");

  const TEST_OPERATOR_MYSQL_ID = 900123988; // fake, test-only, distinct from other test files
  const TEST_BUS_ID = "TEST-BUS-TD04";

  const app = express();
  app.use(express.json());
  app.use("/api", createAttendantExtrasRouter());

  const server = http.createServer(app);
  await new Promise((resolve) => server.listen(0, resolve));
  const port = server.address().port;
  const base = `http://127.0.0.1:${port}/api`;

  const token = jwt.sign(
    { sub: String(TEST_OPERATOR_MYSQL_ID), role: "busattendant", email: "test-td04@example.invalid" },
    process.env.JWT_SECRET,
    { algorithm: "HS256" },
  );
  const headers = { "Content-Type": "application/json", Authorization: `Bearer ${token}` };

  async function getSummary() {
    const res = await fetch(`${base}/dashboard/summary`, { headers });
    const json = await res.json().catch(() => ({}));
    return { status: res.status, json };
  }

  let blockId = null;
  async function cleanup() {
    await Bus.deleteOne({ busId: TEST_BUS_ID }).catch(() => {});
    if (blockId) liveDispatchStore.deleteBlock(blockId);
    await new Promise((resolve) => server.close(resolve));
    await mongoose.disconnect();
  }

  try {
    await Bus.create({
      busId: TEST_BUS_ID,
      plateNumber: "TEST-004",
      operatorMysqlId: TEST_OPERATOR_MYSQL_ID,
      route: "TEST ROUTE — DO NOT USE",
    });

    await t.test("no dispatch block yet -> scheduledDeparture is null", async () => {
      const { status, json } = await getSummary();
      assert.equal(status, 200);
      assert.equal(json.scheduledDeparture, null);
    });

    await t.test("a published schedule block -> scheduledDeparture is the HH:mm string", async () => {
      const block = liveDispatchStore.createBlock({
        busId: TEST_BUS_ID,
        routeId: "TEST-ROUTE-TD04",
        routeLabel: "Malaybalay – Valencia",
        scheduledDeparture: "06:00",
        status: "on-time",
      });
      blockId = block.id;

      const { status, json } = await getSummary();
      assert.equal(status, 200);
      assert.equal(json.scheduledDeparture, "06:00");
    });

    await t.test("an unassigned attendant (no bus) -> scheduledDeparture is null, not an error", async () => {
      const unassignedToken = jwt.sign(
        { sub: "900123989", role: "busattendant", email: "test-td04-unassigned@example.invalid" },
        process.env.JWT_SECRET,
        { algorithm: "HS256" },
      );
      const res = await fetch(`${base}/dashboard/summary`, {
        headers: { Authorization: `Bearer ${unassignedToken}` },
      });
      const json = await res.json();
      assert.equal(res.status, 200);
      assert.equal(json.scheduledDeparture, null);
    });
  } finally {
    await cleanup();
  }
});
_run.finally(() => setTimeout(() => process.exit(0), 300));
