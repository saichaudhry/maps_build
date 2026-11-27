export interface LatLng {
  lat: number;
  lon: number;
}

export type RouteMode = "fastest" | "calm";

/** Per-driver adjustments learned on device (see iOS Models/DriverDNA.swift). */
export interface DriverDNA {
  /** Multiplier on routed travel time; >1 means this driver runs slower than the router assumes. */
  speedFactor?: number;
  /** Extra seconds this driver typically loses per unprotected left turn. */
  leftTurnPenaltySec?: number;
}

export interface RouteResult {
  mode: RouteMode;
  /** Router travel time in seconds (Valhalla, may include historical speeds). */
  durationSec: number;
  distanceM: number;
  /** Encoded polyline, precision 6 (Valhalla native). */
  shape: string;
  maneuverCount: number;
  leftTurns: number;
  signalCount?: number;
}

export interface EtaBand {
  baseSec: number;
  eta50Sec: number;
  eta90Sec: number;
  /** Congestion multiplier applied to the base time. */
  multiplier: number;
  /** Coefficient of variation used to widen the band. */
  cv: number;
  source: "live+profile" | "profile";
}

export interface PlannedRoute extends RouteResult {
  band: EtaBand;
}

export interface PlanRequest {
  origin: LatLng;
  destination: LatLng;
  departAt?: string;
  dna?: DriverDNA;
}

export interface PlanResponse {
  fastest: PlannedRoute;
  calm: PlannedRoute;
  recommended: RouteMode;
  reason: string;
}

export interface LeaveTimeRequest {
  origin: LatLng;
  destination: LatLng;
  /** ISO-8601 arrival deadline. */
  deadline: string;
  /** ISO-8601 earliest acceptable departure (defaults to now). */
  earliest?: string;
  mode?: RouteMode;
  dna?: DriverDNA;
}

export interface LeaveTimeSample {
  departAt: string;
  eta50Sec: number;
  eta90Sec: number;
  feasible: boolean;
}

export interface LeaveTimeResponse {
  feasible: boolean;
  leaveAt: string;
  arriveBy50: string;
  arriveBy90: string;
  slackSec: number;
  /** If infeasible: how late the p90 arrival is when leaving at the earliest time. */
  expectedLateSec?: number;
  timeline: LeaveTimeSample[];
}

export type ErrandCategory =
  | "grocery"
  | "pharmacy"
  | "fuel"
  | "bank"
  | "atm"
  | "post_office"
  | "cafe"
  | "restaurant"
  | "fast_food"
  | "hardware"
  | "convenience"
  | "dry_cleaning"
  | "laundry"
  | "pet"
  | "library"
  | "car_wash"
  | "charging_station"
  | "other";

export interface Errand {
  category: ErrandCategory;
  /** Free-text search used for Photon / name matching, e.g. "Trader Joe's". */
  query: string;
  brand?: string;
  dwellMin: number;
}

export interface Place {
  id: string;
  name: string;
  category: string;
  location: LatLng;
  source: "postgis" | "photon";
  corridorDistanceM?: number;
}

export interface ErrandsRequest {
  origin: LatLng;
  destination: LatLng;
  text: string;
  corridorMeters?: number;
  mode?: RouteMode;
}

export interface ErrandStop {
  errand: Errand;
  place: Place;
  arriveOffsetSec: number;
}

export interface ErrandsResponse {
  parsedBy: "gemini" | "fallback";
  errands: Errand[];
  unmatched: Errand[];
  stops: ErrandStop[];
  totalSec: number;
  directSec: number;
  detourSec: number;
  route?: RouteResult;
}

export interface RerouteGateState {
  pendingCandidateId?: string;
  pendingSince?: number;
  consecutive: number;
  lastSwitchAt?: number;
}

export interface RerouteCheckRequest {
  currentRemainingSec: number;
  candidateRemainingSec: number;
  candidateId: string;
  state?: RerouteGateState;
  /** Epoch ms; defaults to server time. */
  now?: number;
}

export interface RerouteCheckResponse {
  action: "stay" | "pending" | "switch";
  reason: string;
  savingsSec: number;
  state: RerouteGateState;
}
