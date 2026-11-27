import type { RerouteCheckRequest, RerouteCheckResponse, RerouteGateState } from "./types.js";

/**
 * Zero-jitter reroute gate. A candidate route must beat the current one by a
 * meaningful margin, keep beating it across several consecutive checks, and we
 * never flip twice within a cooldown. The gate is stateless on the server: the
 * client echoes `state` back on every check.
 */
export const GATE = {
  minSavingsSec: 120,
  minSavingsRatio: 0.08,
  /** Once pending, the candidate stays alive until savings fall below this fraction of the threshold. */
  releaseFraction: 0.5,
  confirmChecks: 3,
  confirmMs: 90_000,
  cooldownMs: 5 * 60_000,
  /** Too close to arrival for a switch to be worth the cognitive cost. */
  minRemainingSec: 300,
} as const;

export function checkReroute(req: RerouteCheckRequest): RerouteCheckResponse {
  const now = req.now ?? Date.now();
  const prev: RerouteGateState = req.state ?? { consecutive: 0 };
  const savingsSec = Math.round(req.currentRemainingSec - req.candidateRemainingSec);
  const threshold = Math.max(GATE.minSavingsSec, GATE.minSavingsRatio * req.currentRemainingSec);

  const reset = (reason: string): RerouteCheckResponse => ({
    action: "stay",
    reason,
    savingsSec,
    state: { consecutive: 0, ...(prev.lastSwitchAt != null ? { lastSwitchAt: prev.lastSwitchAt } : {}) },
  });

  if (req.currentRemainingSec < GATE.minRemainingSec) return reset("near-arrival");
  if (prev.lastSwitchAt != null && now - prev.lastSwitchAt < GATE.cooldownMs) return reset("cooldown");

  const samePending = prev.pendingCandidateId === req.candidateId;
  // Hysteresis: entering requires the full threshold, staying requires only part of it.
  const bar = samePending ? threshold * GATE.releaseFraction : threshold;
  if (savingsSec < bar) return reset(samePending ? "savings-decayed" : "below-threshold");

  const consecutive = samePending ? prev.consecutive + 1 : 1;
  const pendingSince = samePending && prev.pendingSince != null ? prev.pendingSince : now;
  const confirmed =
    consecutive >= GATE.confirmChecks && now - pendingSince >= GATE.confirmMs && savingsSec >= threshold;

  if (confirmed) {
    return {
      action: "switch",
      reason: "confirmed",
      savingsSec,
      state: { consecutive: 0, lastSwitchAt: now },
    };
  }
  return {
    action: "pending",
    reason: `confirming ${consecutive}/${GATE.confirmChecks}`,
    savingsSec,
    state: {
      pendingCandidateId: req.candidateId,
      pendingSince,
      consecutive,
      ...(prev.lastSwitchAt != null ? { lastSwitchAt: prev.lastSwitchAt } : {}),
    },
  };
}
