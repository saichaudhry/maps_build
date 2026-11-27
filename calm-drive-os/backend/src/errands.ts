import { GoogleGenAI } from "@google/genai";
import pg from "pg";
import { decodePolyline, haversineM, samplePoints } from "./polyline.js";
import { route, timeMatrix } from "./valhalla.js";
import type {
  Errand,
  ErrandCategory,
  ErrandStop,
  ErrandsRequest,
  ErrandsResponse,
  LatLng,
  Place,
  RouteMode,
} from "./types.js";

const MAX_ERRANDS = 8;
const CANDIDATES_PER_ERRAND = 4;

export const ERRAND_CATEGORIES: ErrandCategory[] = [
  "grocery", "pharmacy", "fuel", "bank", "atm", "post_office", "cafe", "restaurant",
  "fast_food", "hardware", "convenience", "dry_cleaning", "laundry", "pet", "library",
  "car_wash", "charging_station", "other",
];

const DEFAULT_DWELL_MIN: Record<ErrandCategory, number> = {
  grocery: 20, pharmacy: 10, fuel: 7, bank: 8, atm: 4, post_office: 10, cafe: 8,
  restaurant: 30, fast_food: 8, hardware: 15, convenience: 5, dry_cleaning: 5, laundry: 5,
  pet: 12, library: 10, car_wash: 12, charging_station: 25, other: 10,
};

// ---------------------------------------------------------------------------
// 1. Parse free text -> structured errands (Gemini Flash, regex fallback)
// ---------------------------------------------------------------------------

let genai: GoogleGenAI | null = null;
function gemini(): GoogleGenAI | null {
  if (!process.env.GEMINI_API_KEY) return null;
  genai ??= new GoogleGenAI({ apiKey: process.env.GEMINI_API_KEY });
  return genai;
}

const ERRAND_JSON_SCHEMA = {
  type: "object",
  properties: {
    errands: {
      type: "array",
      items: {
        type: "object",
        properties: {
          category: { type: "string", enum: ERRAND_CATEGORIES },
          query: { type: "string", description: "Short place search text, e.g. 'CVS pharmacy' or 'gas station'" },
          brand: { type: "string", description: "Specific chain if the user named one, else omit" },
          dwellMin: { type: "number", description: "Expected minutes spent at the stop" },
        },
        required: ["category", "query"],
      },
    },
  },
  required: ["errands"],
} as const;

export async function parseErrands(text: string): Promise<{ errands: Errand[]; parsedBy: "gemini" | "fallback" }> {
  const client = gemini();
  if (client) {
    try {
      const res = await client.models.generateContent({
        model: process.env.GEMINI_MODEL ?? "gemini-3.5-flash",
        contents: text,
        config: {
          systemInstruction:
            "You turn a driver's spoken errand list into structured stops. " +
            "One entry per distinct stop, in the order mentioned. Merge items bought at the same kind of store. " +
            "Never invent errands that were not mentioned.",
          temperature: 0,
          responseMimeType: "application/json",
          responseJsonSchema: ERRAND_JSON_SCHEMA,
        },
      });
      const parsed = JSON.parse(res.text ?? "{}") as { errands?: Partial<Errand>[] };
      const errands = (parsed.errands ?? []).map(normalizeErrand).filter((e): e is Errand => e != null);
      if (errands.length) return { errands: errands.slice(0, MAX_ERRANDS), parsedBy: "gemini" };
    } catch (err) {
      console.warn("[errands] Gemini parse failed, using fallback:", (err as Error).message);
    }
  }
  return { errands: fallbackParse(text).slice(0, MAX_ERRANDS), parsedBy: "fallback" };
}

function normalizeErrand(e: Partial<Errand>): Errand | null {
  const category = ERRAND_CATEGORIES.includes(e.category as ErrandCategory) ? (e.category as ErrandCategory) : "other";
  const query = (e.query ?? e.brand ?? "").trim();
  if (!query) return null;
  const dwell = typeof e.dwellMin === "number" && e.dwellMin > 0 && e.dwellMin < 180 ? e.dwellMin : DEFAULT_DWELL_MIN[category];
  return { category, query, ...(e.brand ? { brand: e.brand.trim() } : {}), dwellMin: dwell };
}

const KEYWORDS: [RegExp, ErrandCategory][] = [
  [/\b(prescription|pharmacy|meds?|medicine|cvs|walgreens|rite ?aid)\b/i, "pharmacy"],
  [/\b(gas|fuel|fill up|petrol|sheetz|wawa)\b/i, "fuel"],
  [/\b(charg(e|ing)|ev|supercharger)\b/i, "charging_station"],
  [/\b(atm|cash)\b/i, "atm"],
  [/\b(bank|deposit)\b/i, "bank"],
  [/\b(post office|mail|package|stamps|usps|ship)\b/i, "post_office"],
  [/\b(coffee|latte|cafe|starbucks)\b/i, "cafe"],
  [/\b(hardware|home depot|lowe'?s|screws|paint)\b/i, "hardware"],
  [/\b(dry ?clean(ing|ers)?)\b/i, "dry_cleaning"],
  [/\b(laundr(y|omat))\b/i, "laundry"],
  [/\b(dog food|cat food|pet|petco|petsmart)\b/i, "pet"],
  [/\b(library|return (the )?books?)\b/i, "library"],
  [/\b(car ?wash)\b/i, "car_wash"],
  [/\b(lunch|dinner|restaurant|takeout|pick up food)\b/i, "restaurant"],
  [/\b(grocer(y|ies)|milk|eggs|bread|produce|supermarket|trader joe'?s|giant|whole foods|aldi)\b/i, "grocery"],
  [/\b(snacks?|convenience)\b/i, "convenience"],
];

const SEARCH_TEXT: Partial<Record<ErrandCategory, string>> = {
  grocery: "grocery store", fuel: "gas station", post_office: "post office", hardware: "hardware store",
  dry_cleaning: "dry cleaner", pet: "pet store", charging_station: "EV charging station", convenience: "convenience store",
};

const KNOWN_BRANDS = ["CVS", "Walgreens", "Rite Aid", "Sheetz", "Wawa", "Starbucks", "Home Depot", "Lowe's",
  "Trader Joe's", "Giant", "Whole Foods", "Aldi", "Target", "Petco", "PetSmart"];

export function fallbackParse(text: string): Errand[] {
  const parts = text
    .split(/,|;|\band then\b|\bthen\b|\band\b|\balso\b/i)
    .map((s) => s.trim())
    .filter(Boolean);
  const seen = new Set<ErrandCategory>();
  const out: Errand[] = [];
  for (const part of parts) {
    const hit = KEYWORDS.find(([re]) => re.test(part));
    if (!hit) continue;
    const category = hit[1];
    if (seen.has(category)) continue;
    seen.add(category);
    const brand = KNOWN_BRANDS.find((b) => part.toLowerCase().includes(b.toLowerCase()));
    out.push({
      category,
      query: brand ?? SEARCH_TEXT[category] ?? category.replace(/_/g, " "),
      ...(brand ? { brand } : {}),
      dwellMin: DEFAULT_DWELL_MIN[category],
    });
  }
  return out;
}

// ---------------------------------------------------------------------------
// 2. Find candidate places along the route corridor (PostGIS, Photon fallback)
// ---------------------------------------------------------------------------

let pool: pg.Pool | null = null;
function db(): pg.Pool | null {
  if (!process.env.DATABASE_URL) return null;
  pool ??= new pg.Pool({ connectionString: process.env.DATABASE_URL, max: 5, connectionTimeoutMillis: 3_000 });
  return pool;
}

function lineWkt(points: LatLng[]): string {
  return `LINESTRING(${points.map((p) => `${p.lon} ${p.lat}`).join(",")})`;
}

async function postgisCandidates(errand: Errand, corridor: LatLng[], corridorM: number): Promise<Place[]> {
  const client = db();
  if (!client) return [];
  const { rows } = await client.query<{
    id: string; name: string | null; category: string; lat: number; lon: number; dist: number;
  }>(
    `WITH corridor AS (SELECT ST_GeogFromText($1) AS g)
     SELECT p.id::text, p.name, p.category,
            ST_Y(p.geom::geometry) AS lat, ST_X(p.geom::geometry) AS lon,
            ST_Distance(p.geom, corridor.g) AS dist
       FROM places p, corridor
      WHERE p.category = $2
        AND ST_DWithin(p.geom, corridor.g, $3)
        AND ($4::text IS NULL OR p.name ILIKE '%' || $4 || '%' OR p.brand ILIKE '%' || $4 || '%')
      ORDER BY dist
      LIMIT $5`,
    [`SRID=4326;${lineWkt(corridor)}`, errand.category, corridorM, errand.brand ?? null, CANDIDATES_PER_ERRAND],
  );
  return rows.map((r) => ({
    id: `pg:${r.id}`,
    name: r.name ?? errand.query,
    category: r.category,
    location: { lat: r.lat, lon: r.lon },
    source: "postgis" as const,
    corridorDistanceM: Math.round(r.dist),
  }));
}

interface PhotonFeature {
  geometry: { coordinates: [number, number] };
  properties: { osm_id?: number; osm_type?: string; name?: string; osm_value?: string };
}

/** Distance from p to the nearest sampled corridor vertex (good enough for filtering). */
function corridorDistanceM(p: LatLng, corridor: LatLng[]): number {
  let best = Number.POSITIVE_INFINITY;
  for (const c of corridor) best = Math.min(best, haversineM(p, c));
  return best;
}

// Photon is name-based text search; an OSM tag filter keeps "gas station" from matching buildings.
const PHOTON_TAG: Partial<Record<ErrandCategory, string>> = {
  grocery: "shop:supermarket", pharmacy: "amenity:pharmacy", fuel: "amenity:fuel", bank: "amenity:bank",
  atm: "amenity:atm", post_office: "amenity:post_office", cafe: "amenity:cafe", hardware: "shop:hardware",
  convenience: "shop:convenience", dry_cleaning: "shop:dry_cleaning", laundry: "shop:laundry", pet: "shop:pet",
  library: "amenity:library", car_wash: "amenity:car_wash", charging_station: "amenity:charging_station",
  restaurant: "amenity:restaurant", fast_food: "amenity:fast_food",
};

async function photonCandidates(errand: Errand, corridor: LatLng[], corridorM: number): Promise<Place[]> {
  const mid = corridor[Math.floor(corridor.length / 2)];
  if (!mid) return [];
  const url = new URL("https://photon.komoot.io/api/");
  url.searchParams.set("q", errand.brand ?? errand.query);
  url.searchParams.set("lat", String(mid.lat));
  url.searchParams.set("lon", String(mid.lon));
  url.searchParams.set("limit", "15");
  const tag = PHOTON_TAG[errand.category];
  if (tag) url.searchParams.set("osm_tag", tag);
  // Restrict to the corridor's bounding box, padded by the corridor width (~111 km per degree).
  const pad = corridorM / 111_000;
  const lats = corridor.map((p) => p.lat);
  const lons = corridor.map((p) => p.lon);
  url.searchParams.set(
    "bbox",
    [Math.min(...lons) - pad, Math.min(...lats) - pad, Math.max(...lons) + pad, Math.max(...lats) + pad].join(","),
  );
  try {
    const res = await fetch(url, {
      headers: { "user-agent": "calm-drive-os/0.1" },
      signal: AbortSignal.timeout(5_000),
    });
    if (!res.ok) return [];
    const data = (await res.json()) as { features?: PhotonFeature[] };
    return (data.features ?? [])
      .map((f): Place => {
        const [lon, lat] = f.geometry.coordinates;
        const location = { lat, lon };
        return {
          id: `photon:${f.properties.osm_type ?? "x"}${f.properties.osm_id ?? `${lat},${lon}`}`,
          name: f.properties.name ?? errand.query,
          category: errand.category,
          location,
          source: "photon",
          corridorDistanceM: Math.round(corridorDistanceM(location, corridor)),
        };
      })
      // Photon has no corridor filter, so be a little more generous than PostGIS.
      .filter((p) => (p.corridorDistanceM ?? Infinity) <= corridorM * 2)
      .sort((a, b) => (a.corridorDistanceM ?? 0) - (b.corridorDistanceM ?? 0))
      .slice(0, CANDIDATES_PER_ERRAND);
  } catch {
    return [];
  }
}

export async function findCandidates(errand: Errand, corridor: LatLng[], corridorM: number): Promise<Place[]> {
  try {
    const rows = await postgisCandidates(errand, corridor, corridorM);
    if (rows.length) return rows;
  } catch (err) {
    console.warn("[errands] PostGIS query failed, using Photon:", (err as Error).message);
  }
  return photonCandidates(errand, corridor, corridorM);
}

// ---------------------------------------------------------------------------
// 3. Generalized TSP: pick one candidate per errand + visiting order
//    (branch-and-bound on the Valhalla time matrix)
// ---------------------------------------------------------------------------

export interface TspInput {
  /** Square matrix over nodes [origin, ...candidates, destination] in seconds. */
  matrix: number[][];
  /** groups[e] = node indices that can satisfy errand e. */
  groups: number[][];
  /** Dwell seconds per errand. */
  dwellSec: number[];
}

export interface TspResult {
  cost: number;
  /** Node index visited for each step, in order (excludes origin / destination). */
  order: number[];
  /** Errand index served at each step. */
  errandOrder: number[];
}

export function solveErrandTsp({ matrix, groups, dwellSec }: TspInput): TspResult | null {
  const n = matrix.length;
  const origin = 0;
  const dest = n - 1;
  const E = groups.length;
  const d = (a: number, b: number) => matrix[a]?.[b] ?? Number.POSITIVE_INFINITY;

  if (E === 0) {
    const c = d(origin, dest);
    return Number.isFinite(c) ? { cost: c, order: [], errandOrder: [] } : null;
  }

  // Admissible bound pieces: cheapest way to ENTER any node of errand e, and
  // cheapest way to reach the destination from each node.
  const minEnter = groups.map((g) => {
    let best = Number.POSITIVE_INFINITY;
    for (const v of g) for (let u = 0; u < n - 1; u++) if (u !== v) best = Math.min(best, d(u, v));
    return best;
  });

  // Greedy nearest-neighbour seed for the upper bound.
  let best: TspResult | null = null;
  {
    let cur = origin;
    let cost = 0;
    const order: number[] = [];
    const errandOrder: number[] = [];
    const left = new Set(groups.map((_, i) => i));
    while (left.size) {
      let pick: [number, number, number] | null = null; // [errand, node, edge]
      for (const e of left) for (const v of groups[e] ?? []) {
        const c = d(cur, v);
        if (!pick || c < pick[2]) pick = [e, v, c];
      }
      if (!pick || !Number.isFinite(pick[2])) break;
      cost += pick[2] + (dwellSec[pick[0]] ?? 0);
      order.push(pick[1]);
      errandOrder.push(pick[0]);
      cur = pick[1];
      left.delete(pick[0]);
    }
    if (!left.size && Number.isFinite(d(cur, dest))) best = { cost: cost + d(cur, dest), order, errandOrder };
  }

  const full = (1 << E) - 1;
  // Safety valve: the search runs on the event loop, so cap work and keep the incumbent.
  let budget = 2_000_000;

  const dfs = (cur: number, mask: number, cost: number, order: number[], errandOrder: number[]) => {
    if (--budget < 0) return;
    if (mask === full) {
      const total = cost + d(cur, dest);
      if (Number.isFinite(total) && (!best || total < best.cost)) {
        best = { cost: total, order: [...order], errandOrder: [...errandOrder] };
      }
      return;
    }
    // Lower bound: remaining entries + remaining dwell + cheapest final hop.
    let bound = cost;
    let finalHop = d(cur, dest);
    for (let e = 0; e < E; e++) {
      if (mask & (1 << e)) continue;
      bound += (minEnter[e] ?? 0) + (dwellSec[e] ?? 0);
      for (const v of groups[e] ?? []) finalHop = Math.min(finalHop, d(v, dest));
    }
    bound += Number.isFinite(finalHop) ? finalHop : 0;
    if (best && bound >= best.cost) return;

    // Expand cheapest edges first so good solutions tighten the bound early.
    const moves: [number, number, number][] = [];
    for (let e = 0; e < E; e++) {
      if (mask & (1 << e)) continue;
      for (const v of groups[e] ?? []) {
        const c = d(cur, v);
        if (Number.isFinite(c)) moves.push([e, v, c]);
      }
    }
    moves.sort((a, b) => a[2] - b[2]);
    for (const [e, v, c] of moves) {
      order.push(v);
      errandOrder.push(e);
      dfs(v, mask | (1 << e), cost + c + (dwellSec[e] ?? 0), order, errandOrder);
      order.pop();
      errandOrder.pop();
    }
  };
  dfs(origin, 0, 0, [], []);
  return best;
}

// ---------------------------------------------------------------------------
// 4. Orchestration
// ---------------------------------------------------------------------------

function fallbackMatrix(points: LatLng[]): number[][] {
  // ~35 km/h effective urban speed with a 1.35 detour factor.
  return points.map((a) => points.map((b) => (haversineM(a, b) * 1.35) / (35 / 3.6)));
}

export async function planErrands(req: ErrandsRequest): Promise<ErrandsResponse> {
  const mode: RouteMode = req.mode ?? "calm";
  const corridorM = Math.min(5_000, Math.max(200, req.corridorMeters ?? 1_500));

  const [{ errands, parsedBy }, direct] = await Promise.all([
    parseErrands(req.text),
    route([req.origin, req.destination], mode).catch(() => null),
  ]);

  const corridor = direct
    ? samplePoints(decodePolyline(direct.shape, 6), 200)
    : [req.origin, req.destination];
  const directSec = direct?.durationSec ?? fallbackMatrix([req.origin, req.destination])[0]?.[1] ?? 0;

  const candidateLists = await Promise.all(errands.map((e) => findCandidates(e, corridor, corridorM)));
  const matched: { errand: Errand; places: Place[] }[] = [];
  const unmatched: Errand[] = [];
  errands.forEach((e, i) => {
    const places = candidateLists[i] ?? [];
    if (places.length) matched.push({ errand: e, places });
    else unmatched.push(e);
  });

  const nodes: LatLng[] = [req.origin];
  const nodePlace: (Place | null)[] = [null];
  const groups: number[][] = matched.map(({ places }) =>
    places.map((p) => {
      nodes.push(p.location);
      nodePlace.push(p);
      return nodes.length - 1;
    }),
  );
  nodes.push(req.destination);
  nodePlace.push(null);

  let matrix: number[][];
  try {
    matrix = await timeMatrix(nodes, mode);
  } catch (err) {
    console.warn("[errands] Valhalla matrix failed, using haversine:", (err as Error).message);
    matrix = fallbackMatrix(nodes);
  }

  const dwellSec = matched.map(({ errand }) => errand.dwellMin * 60);
  const solution = solveErrandTsp({ matrix, groups, dwellSec });
  if (!solution) {
    return { parsedBy, errands, unmatched: errands, stops: [], totalSec: directSec, directSec, detourSec: 0 };
  }

  const stops: ErrandStop[] = [];
  let t = 0;
  let prev = 0;
  solution.order.forEach((node, step) => {
    const e = solution.errandOrder[step] ?? 0;
    t += matrix[prev]?.[node] ?? 0;
    const place = nodePlace[node];
    const m = matched[e];
    if (place && m) stops.push({ errand: m.errand, place, arriveOffsetSec: Math.round(t) });
    t += dwellSec[e] ?? 0;
    prev = node;
  });

  const routed = await route([req.origin, ...stops.map((s) => s.place.location), req.destination], mode).catch(
    () => undefined,
  );

  const totalSec = Math.round(solution.cost);
  return {
    parsedBy,
    errands,
    unmatched,
    stops,
    totalSec,
    directSec: Math.round(directSec),
    detourSec: Math.max(0, totalSec - Math.round(directSec)),
    ...(routed ? { route: routed } : {}),
  };
}

/** Count signalized intersections within ~25 m of a route (used in calmness scoring). */
export async function countSignals(shape: string): Promise<number | undefined> {
  const client = db();
  if (!client) return undefined;
  try {
    const pts = samplePoints(decodePolyline(shape, 6), 400);
    if (pts.length < 2) return 0;
    const { rows } = await client.query<{ n: string }>(
      `SELECT count(*)::text AS n FROM traffic_signals
        WHERE ST_DWithin(geom, ST_GeogFromText($1), 25)`,
      [`SRID=4326;${lineWkt(pts)}`],
    );
    return Number(rows[0]?.n ?? 0);
  } catch {
    return undefined;
  }
}
