import { etaBand } from "./traffic.js";
import type { LeaveTimeResponse, LeaveTimeSample } from "./types.js";

const STEP_MS = 5 * 60_000;
const MAX_LOOKBACK_MS = 12 * 60 * 60_000;

export interface LeaveTimeInput {
  /** Personalized router time (seconds). */
  baseSec: number;
  liveFactor: number | null;
  deadline: Date;
  earliest?: Date;
  now?: Date;
}

/**
 * Scan departure times in 5-minute steps from `earliest` up to the deadline and
 * return the LATEST t* such that t* + ETA90(t*) <= deadline. ETA is not monotone
 * in t (rush hour can make leaving later worse), so every step is evaluated.
 */
export function optimizeLeaveTime(input: LeaveTimeInput): LeaveTimeResponse {
  const now = input.now ?? new Date();
  const deadlineMs = input.deadline.getTime();
  let startMs = Math.max(input.earliest?.getTime() ?? now.getTime(), deadlineMs - MAX_LOOKBACK_MS);
  // Align to the 5-minute grid so the nudge reads "leave at 8:35", not "8:33:17".
  startMs = Math.ceil(startMs / STEP_MS) * STEP_MS;

  const timeline: LeaveTimeSample[] = [];
  let best: { t: number; eta50: number; eta90: number } | undefined;

  for (let t = startMs; t <= deadlineMs; t += STEP_MS) {
    const band = etaBand(input.baseSec, new Date(t), input.liveFactor, now);
    const feasible = t + band.eta90Sec * 1000 <= deadlineMs;
    timeline.push({
      departAt: new Date(t).toISOString(),
      eta50Sec: band.eta50Sec,
      eta90Sec: band.eta90Sec,
      feasible,
    });
    if (feasible) best = { t, eta50: band.eta50Sec, eta90: band.eta90Sec };
  }

  if (best) {
    return {
      feasible: true,
      leaveAt: new Date(best.t).toISOString(),
      arriveBy50: new Date(best.t + best.eta50 * 1000).toISOString(),
      arriveBy90: new Date(best.t + best.eta90 * 1000).toISOString(),
      slackSec: Math.round((deadlineMs - (best.t + best.eta90 * 1000)) / 1000),
      timeline,
    };
  }

  // Nothing works: leave as early as allowed and report how late p90 lands.
  const leaveMs = Math.max(input.earliest?.getTime() ?? now.getTime(), now.getTime());
  const band = etaBand(input.baseSec, new Date(leaveMs), input.liveFactor, now);
  const arrive90 = leaveMs + band.eta90Sec * 1000;
  return {
    feasible: false,
    leaveAt: new Date(leaveMs).toISOString(),
    arriveBy50: new Date(leaveMs + band.eta50Sec * 1000).toISOString(),
    arriveBy90: new Date(arrive90).toISOString(),
    slackSec: Math.round((deadlineMs - arrive90) / 1000),
    expectedLateSec: Math.max(0, Math.round((arrive90 - deadlineMs) / 1000)),
    timeline,
  };
}
