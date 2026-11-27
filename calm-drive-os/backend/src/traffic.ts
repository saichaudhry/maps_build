import { decodePolyline, samplePoints } from "./polyline.js";
import type { DriverDNA, EtaBand, LatLng, RouteResult } from "./types.js";

const TOMTOM_KEY = process.env.TOMTOM_API_KEY;
const Z90 = 1.2816; // standard-normal 90th percentile

interface FlowSegment {
  flowSegmentData?: {
    currentSpeed: number;
    freeFlowSpeed: number;
    confidence?: number;
    roadClosure?: boolean;
  };
}

const flowCache = new Map<string, { at: number; ratio: number | null }>();
const FLOW_TTL_MS = 2 * 60_000;

/** freeFlowSpeed / currentSpeed at one point (>= 1 means slower than free flow). */
async function flowRatioAt(p: LatLng): Promise<number | null> {
  if (!TOMTOM_KEY) return null;
  const key = `${p.lat.toFixed(3)},${p.lon.toFixed(3)}`;
  const hit = flowCache.get(key);
  if (hit && Date.now() - hit.at < FLOW_TTL_MS) return hit.ratio;

  let ratio: number | null = null;
  try {
    const url =
      `https://api.tomtom.com/traffic/services/4/flowSegmentData/absolute/10/json` +
      `?point=${p.lat},${p.lon}&unit=KMPH&key=${encodeURIComponent(TOMTOM_KEY)}`;
    const res = await fetch(url, { signal: AbortSignal.timeout(4_000) });
    if (res.ok) {
      const seg = ((await res.json()) as FlowSegment).flowSegmentData;
      if (seg && seg.currentSpeed > 0 && seg.freeFlowSpeed > 0 && !seg.roadClosure) {
        // Low-confidence readings are pulled toward 1.0 (no information).
        const raw = seg.freeFlowSpeed / seg.currentSpeed;
        const conf = Math.min(1, Math.max(0, seg.confidence ?? 0.7));
        ratio = 1 + (raw - 1) * conf;
      }
    }
  } catch {
    ratio = null;
  }
  flowCache.set(key, { at: Date.now(), ratio });
  return ratio;
}

/**
 * Live congestion multiplier for a route: mean TomTom flow ratio across a few
 * sample points. Returns null when TomTom is unavailable.
 */
export async function liveCongestionFactor(route: RouteResult, samples = 5): Promise<number | null> {
  const pts = samplePoints(decodePolyline(route.shape, 6), samples);
  const ratios = (await Promise.all(pts.map(flowRatioAt))).filter((r): r is number => r != null);
  if (!ratios.length) return null;
  const mean = ratios.reduce((a, b) => a + b, 0) / ratios.length;
  return Math.min(3, Math.max(0.9, mean));
}

/**
 * Typical congestion multiplier and coefficient of variation by time of day.
 * Hand-tuned weekday/weekend curve; replace with learned profiles later.
 */
export function timeOfDayProfile(at: Date): { multiplier: number; cv: number } {
  const day = at.getDay();
  const h = at.getHours() + at.getMinutes() / 60;
  const weekend = day === 0 || day === 6;

  if (weekend) {
    if (h >= 11 && h < 18) return { multiplier: 1.12, cv: 0.1 };
    if (h >= 6 && h < 22) return { multiplier: 1.05, cv: 0.07 };
    return { multiplier: 1.0, cv: 0.05 };
  }
  if (h >= 7 && h < 9) return { multiplier: 1.35, cv: 0.18 }; // AM peak
  if (h >= 16 && h < 18.5) return { multiplier: 1.4, cv: 0.2 }; // PM peak
  if ((h >= 6 && h < 7) || (h >= 9 && h < 10) || (h >= 15 && h < 16) || (h >= 18.5 && h < 19.5)) {
    return { multiplier: 1.2, cv: 0.13 }; // shoulders
  }
  if (h >= 10 && h < 15) return { multiplier: 1.1, cv: 0.09 }; // midday
  if (h >= 19.5 && h < 23) return { multiplier: 1.04, cv: 0.07 };
  return { multiplier: 1.0, cv: 0.05 }; // overnight
}

/** Router time adjusted by the driver's learned habits. */
export function personalizedBaseSec(route: RouteResult, dna?: DriverDNA): number {
  const speed = clamp(dna?.speedFactor ?? 1, 0.7, 1.5);
  const leftPenalty = clamp(dna?.leftTurnPenaltySec ?? 0, 0, 90);
  return route.durationSec * speed + route.leftTurns * leftPenalty;
}

/**
 * ETA50 / ETA90 for departing at `departAt`.
 * Live traffic dominates for near-term departures and fades out over an hour,
 * after which the time-of-day profile takes over. Travel time is modeled as
 * log-normal, so ETA90 = ETA50 * exp(z90 * sigma) with sigma ~= cv.
 */
export function etaBand(
  baseSec: number,
  departAt: Date,
  liveFactor: number | null,
  now: Date = new Date(),
): EtaBand {
  const profile = timeOfDayProfile(departAt);
  const minutesAhead = Math.max(0, (departAt.getTime() - now.getTime()) / 60_000);
  const w = liveFactor == null ? 0 : Math.max(0, 1 - minutesAhead / 60);

  const multiplier = w * (liveFactor ?? 1) + (1 - w) * profile.multiplier;
  // Live readings shrink uncertainty a bit; forecasts far out widen it.
  const horizonWiden = Math.min(0.05, minutesAhead / 60 / 100);
  const cv = profile.cv * (1 - 0.35 * w) + horizonWiden;

  const eta50 = baseSec * multiplier;
  const eta90 = eta50 * Math.exp(Z90 * cv) + 60; // +60 s for parking / last-block friction
  return {
    baseSec: Math.round(baseSec),
    eta50Sec: Math.round(eta50),
    eta90Sec: Math.round(eta90),
    multiplier: Number(multiplier.toFixed(3)),
    cv: Number(cv.toFixed(3)),
    source: w > 0 ? "live+profile" : "profile",
  };
}

function clamp(v: number, lo: number, hi: number): number {
  return Math.min(hi, Math.max(lo, v));
}
