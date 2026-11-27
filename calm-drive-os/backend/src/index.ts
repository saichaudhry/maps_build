import { readFile } from "node:fs/promises";
import { serve } from "@hono/node-server";
import { Hono } from "hono";
import { cors } from "hono/cors";
import { logger } from "hono/logger";
import { countSignals, planErrands } from "./errands.js";
import { optimizeLeaveTime } from "./leaveTime.js";
import { checkReroute } from "./reroute.js";
import { etaBand, liveCongestionFactor, personalizedBaseSec } from "./traffic.js";
import type {
  DriverDNA,
  ErrandsRequest,
  LatLng,
  LeaveTimeRequest,
  PlannedRoute,
  PlanRequest,
  PlanResponse,
  RerouteCheckRequest,
  RouteMode,
  RouteResult,
} from "./types.js";
import { route } from "./valhalla.js";

class BadRequest extends Error {}

function latLng(v: unknown, field: string): LatLng {
  const o = v as Partial<LatLng> | undefined;
  if (
    !o || typeof o.lat !== "number" || typeof o.lon !== "number" ||
    Math.abs(o.lat) > 90 || Math.abs(o.lon) > 180
  ) {
    throw new BadRequest(`${field} must be {lat, lon}`);
  }
  return { lat: o.lat, lon: o.lon };
}

function isoDate(v: unknown, field: string): Date {
  const d = typeof v === "string" ? new Date(v) : null;
  if (!d || Number.isNaN(d.getTime())) throw new BadRequest(`${field} must be an ISO-8601 date`);
  return d;
}

function mode(v: unknown, fallback: RouteMode): RouteMode {
  return v === "fastest" || v === "calm" ? v : fallback;
}

function dna(v: unknown): DriverDNA | undefined {
  if (!v || typeof v !== "object") return undefined;
  const o = v as DriverDNA;
  return {
    ...(typeof o.speedFactor === "number" ? { speedFactor: o.speedFactor } : {}),
    ...(typeof o.leftTurnPenaltySec === "number" ? { leftTurnPenaltySec: o.leftTurnPenaltySec } : {}),
  };
}

async function withBand(r: RouteResult, departAt: Date, profile?: DriverDNA): Promise<PlannedRoute> {
  const [live, signals] = await Promise.all([liveCongestionFactor(r), countSignals(r.shape)]);
  const band = etaBand(personalizedBaseSec(r, profile), departAt, live);
  return { ...r, ...(signals != null ? { signalCount: signals } : {}), band };
}

const app = new Hono();
app.use("*", logger());
app.use("*", cors());

app.onError((err, c) => {
  if (err instanceof BadRequest) return c.json({ error: err.message }, 400);
  console.error(err);
  return c.json({ error: "internal_error", detail: err.message }, 502);
});

/** Browser preview of the backend (map + routes); not part of the iOS app. */
app.get("/", async (c) => c.html(await readFile(new URL("../public/index.html", import.meta.url), "utf8")));

app.get("/health", (c) =>
  c.json({
    ok: true,
    valhalla: process.env.VALHALLA_URL ?? "http://localhost:8002",
    postgis: Boolean(process.env.DATABASE_URL),
    gemini: Boolean(process.env.GEMINI_API_KEY),
    tomtom: Boolean(process.env.TOMTOM_API_KEY),
    time: new Date().toISOString(),
  }),
);

/** Fastest vs Calm, each with an ETA50/ETA90 band, plus a recommendation. */
app.post("/plan", async (c) => {
  const body = (await c.req.json().catch(() => ({}))) as Partial<PlanRequest>;
  const origin = latLng(body.origin, "origin");
  const destination = latLng(body.destination, "destination");
  const departAt = body.departAt ? isoDate(body.departAt, "departAt") : new Date();
  const profile = dna(body.dna);

  const [fastRaw, calmRaw] = await Promise.all([
    route([origin, destination], "fastest", body.departAt),
    route([origin, destination], "calm", body.departAt),
  ]);
  const [fastest, calm] = await Promise.all([
    withBand(fastRaw, departAt, profile),
    withBand(calmRaw, departAt, profile),
  ]);

  // Calm wins if its worst case costs at most max(3 min, 10%) more than fastest's worst case.
  const extra = calm.band.eta90Sec - fastest.band.eta90Sec;
  const allowance = Math.max(180, 0.1 * fastest.band.eta90Sec);
  const recommended: RouteMode = extra <= allowance ? "calm" : "fastest";
  const reason =
    recommended === "calm"
      ? `Calm route costs ${Math.max(0, Math.round(extra / 60))} min more at p90 with ` +
        `${fastest.maneuverCount - calm.maneuverCount} fewer maneuvers`
      : `Calm route would cost ${Math.round(extra / 60)} min more at p90`;

  const res: PlanResponse = { fastest, calm, recommended, reason };
  return c.json(res);
});

/** Latest departure t* such that t* + ETA90(t*) <= deadline. */
app.post("/leave-time", async (c) => {
  const body = (await c.req.json().catch(() => ({}))) as Partial<LeaveTimeRequest>;
  const origin = latLng(body.origin, "origin");
  const destination = latLng(body.destination, "destination");
  const deadline = isoDate(body.deadline, "deadline");
  const earliest = body.earliest ? isoDate(body.earliest, "earliest") : undefined;
  const m = mode(body.mode, "calm");

  const r = await route([origin, destination], m);
  const live = await liveCongestionFactor(r);
  const result = optimizeLeaveTime({
    baseSec: personalizedBaseSec(r, dna(body.dna)),
    liveFactor: live,
    deadline,
    ...(earliest ? { earliest } : {}),
  });
  return c.json({ mode: m, route: r, ...result });
});

/** Natural-language errands -> corridor places -> optimal stop order. */
app.post("/errands", async (c) => {
  const body = (await c.req.json().catch(() => ({}))) as Partial<ErrandsRequest>;
  const origin = latLng(body.origin, "origin");
  const destination = latLng(body.destination, "destination");
  if (typeof body.text !== "string" || !body.text.trim()) throw new BadRequest("text is required");
  const result = await planErrands({
    origin,
    destination,
    text: body.text.slice(0, 2_000),
    ...(typeof body.corridorMeters === "number" ? { corridorMeters: body.corridorMeters } : {}),
    mode: mode(body.mode, "calm"),
  });
  return c.json(result);
});

/** Hysteresis-gated reroute decision; client echoes `state` back each call. */
app.post("/reroute/check", async (c) => {
  const body = (await c.req.json().catch(() => ({}))) as Partial<RerouteCheckRequest>;
  if (typeof body.currentRemainingSec !== "number" || typeof body.candidateRemainingSec !== "number") {
    throw new BadRequest("currentRemainingSec and candidateRemainingSec are required numbers");
  }
  if (typeof body.candidateId !== "string") throw new BadRequest("candidateId is required");
  return c.json(
    checkReroute({
      currentRemainingSec: body.currentRemainingSec,
      candidateRemainingSec: body.candidateRemainingSec,
      candidateId: body.candidateId,
      ...(body.state ? { state: body.state } : {}),
      ...(typeof body.now === "number" ? { now: body.now } : {}),
    }),
  );
});

const port = Number(process.env.PORT ?? 3000);
serve({ fetch: app.fetch, port }, (info) => {
  console.log(`calm-drive-os backend listening on http://localhost:${info.port}`);
});

export default app;
