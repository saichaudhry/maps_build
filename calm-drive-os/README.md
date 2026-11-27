# Calm Drive OS (MVP)

Calm-first driving: a "Calm" route alongside the fastest one, ETA50/ETA90 confidence bands,
a "leave by" nudge (latest t* with ETA90 <= deadline) as a Live Activity, voice errands fitted
into the trip, and a CarPlay map.

## Backend (`backend/`)

```bash
cd backend
cp .env.example .env              # add GEMINI_API_KEY / TOMTOM_API_KEY (both optional)
docker compose up -d              # Valhalla :8002 (first run builds PA tiles, ~30+ min) + PostGIS :5432
./scripts/import-osm.sh           # POIs, traffic signals, parking -> PostGIS
npm install && npm run dev        # http://localhost:3000
```

**Quick look without Docker:** `npm run preview`, then open http://localhost:3100. It routes through the
public FOSSGIS Valhalla server (fair-use, demos only) and Photon. Click the map to set start and destination.

| Endpoint | Purpose |
|---|---|
| `GET /health` | config / dependency flags |
| `POST /plan` | `{origin, destination, departAt?, dna?}` → fastest + calm routes with ETA bands and a recommendation |
| `POST /leave-time` | `{origin, destination, deadline, earliest?, mode?, dna?}` → latest safe departure + 5-min timeline |
| `POST /errands` | `{origin, destination, text, corridorMeters?, mode?}` → parsed errands, chosen places, optimal order |
| `POST /reroute/check` | `{currentRemainingSec, candidateRemainingSec, candidateId, state?}` → stay / pending / switch |

Fallbacks: no Gemini key → keyword parser; PostGIS empty/unreachable → Photon geocoder;
Valhalla matrix failure → haversine estimate; no TomTom key → time-of-day profile only.
The time-of-day profile uses the server clock, so set `TZ` to the service area's zone.

## iOS (`ios/CalmDriveOS/`)

```bash
brew install xcodegen
cd ios/CalmDriveOS && xcodegen generate && open CalmDriveOS.xcodeproj
```

iOS 17+, Swift 6, MapLibre Native via SPM. Targets: `CalmDriveOS` (app + CarPlay scene) and
`CalmDriveWidgets` (Live Activity). Set your team for signing. The CarPlay maps entitlement
requires Apple approval for device builds; the CarPlay Simulator works without it.
The app reads the backend URL from `CalmDriveAPIBaseURL` in `project.yml` (default `http://localhost:3000`).
