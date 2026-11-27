import { decodePolyline, encodePolyline } from "./polyline.js";
import type { LatLng, RouteMode, RouteResult } from "./types.js";

const VALHALLA_URL = (process.env.VALHALLA_URL ?? "http://localhost:8002").replace(/\/$/, "");

/**
 * Costing profiles. Both use Valhalla's `auto` costing; "calm" trades a little
 * time for fewer maneuvers, less highway weaving, and no cut-throughs.
 */
export function costingFor(mode: RouteMode): { costing: "auto"; costing_options: { auto: Record<string, number> } } {
  if (mode === "fastest") {
    return {
      costing: "auto",
      costing_options: { auto: { maneuver_penalty: 5, use_highways: 1.0, use_tolls: 0.5 } },
    };
  }
  return {
    costing: "auto",
    costing_options: {
      auto: {
        maneuver_penalty: 40, // every turn costs ~40 s of "stress"
        use_highways: 0.35,
        use_tolls: 0.3,
        use_living_streets: 0.1,
        service_penalty: 60, // avoid parking-lot / alley cut-throughs
        use_tracks: 0,
        gate_cost: 120,
        closure_factor: 9,
      },
    },
  };
}

// Valhalla maneuver types for left turns: 13 uturn-left, 14 sharp-left, 15 left
const LEFT_TURN_TYPES = new Set([13, 14, 15]);

interface ValhallaManeuver {
  type: number;
}
interface ValhallaLeg {
  shape: string;
  maneuvers?: ValhallaManeuver[];
  summary: { time: number; length: number };
}
interface ValhallaRouteResponse {
  trip: {
    legs: ValhallaLeg[];
    summary: { time: number; length: number };
    units?: string;
  };
}

/**
 * Valhalla wants local wall-clock "YYYY-MM-DDTHH:MM" at the origin. If the client
 * sends an ISO string with its own offset, the first 16 chars are exactly that.
 */
function toValhallaDateTime(iso?: string): { type: 1; value: string } | undefined {
  if (!iso) return undefined;
  const m = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})/.exec(iso);
  return m?.[1] ? { type: 1, value: m[1] } : undefined;
}

async function postJson<T>(path: string, body: unknown, timeoutMs = 10_000): Promise<T> {
  const res = await fetch(`${VALHALLA_URL}${path}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!res.ok) {
    const text = await res.text().catch(() => "");
    throw new Error(`Valhalla ${path} ${res.status}: ${text.slice(0, 300)}`);
  }
  return (await res.json()) as T;
}

/** Route through 2+ locations (origin, optional stops, destination). */
export async function route(
  locations: LatLng[],
  mode: RouteMode,
  departAt?: string,
): Promise<RouteResult> {
  if (locations.length < 2) throw new Error("route needs at least 2 locations");
  const body = {
    // Every location is a real stop (errands park), so all are "break".
    locations: locations.map((l) => ({ lat: l.lat, lon: l.lon, type: "break" })),
    ...costingFor(mode),
    units: "kilometers",
    // "maneuvers" keeps the maneuver list (needed for turn counts) but skips instruction text.
    directions_options: { units: "kilometers", directions_type: "maneuvers" },
    ...(toValhallaDateTime(departAt) ? { date_time: toValhallaDateTime(departAt) } : {}),
  };
  const data = await postJson<ValhallaRouteResponse>("/route", body);
  const legs = data.trip.legs;

  let leftTurns = 0;
  let maneuverCount = 0;
  const points: LatLng[] = [];
  for (const leg of legs) {
    for (const m of leg.maneuvers ?? []) {
      maneuverCount++;
      if (LEFT_TURN_TYPES.has(m.type)) leftTurns++;
    }
    const decoded = decodePolyline(leg.shape, 6);
    // Legs share their junction point; drop the duplicate.
    points.push(...(points.length ? decoded.slice(1) : decoded));
  }

  return {
    mode,
    durationSec: Math.round(data.trip.summary.time),
    distanceM: Math.round(data.trip.summary.length * 1000),
    shape: legs.length === 1 && legs[0] ? legs[0].shape : encodePolyline(points, 6),
    maneuverCount,
    leftTurns,
  };
}

interface MatrixCell {
  time: number | null;
  distance: number | null;
}
interface MatrixResponse {
  sources_to_targets: MatrixCell[][];
}

/**
 * Full NxN travel-time matrix (seconds) via /sources_to_targets.
 * Unreachable pairs come back as Infinity.
 */
export async function timeMatrix(points: LatLng[], mode: RouteMode): Promise<number[][]> {
  const locs = points.map((p) => ({ lat: p.lat, lon: p.lon }));
  const { costing, costing_options } = costingFor(mode);
  const data = await postJson<MatrixResponse>(
    "/sources_to_targets",
    { sources: locs, targets: locs, costing, costing_options },
    15_000,
  );
  return data.sources_to_targets.map((row) =>
    row.map((cell) => (cell.time == null ? Number.POSITIVE_INFINITY : cell.time)),
  );
}
