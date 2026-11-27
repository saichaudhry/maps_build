CREATE EXTENSION IF NOT EXISTS postgis;

-- Points of interest usable as errand stops (shops, pharmacies, fuel, etc.)
CREATE TABLE IF NOT EXISTS places (
  id          BIGSERIAL PRIMARY KEY,
  osm_id      BIGINT,
  osm_type    CHAR(1),                -- n / w / r
  name        TEXT,
  category    TEXT NOT NULL,          -- normalized: grocery, pharmacy, fuel, ...
  brand       TEXT,
  tags        JSONB NOT NULL DEFAULT '{}'::jsonb,
  geom        GEOGRAPHY(POINT, 4326) NOT NULL,
  UNIQUE (osm_type, osm_id)
);
CREATE INDEX IF NOT EXISTS places_geom_gix ON places USING GIST (geom);
CREATE INDEX IF NOT EXISTS places_category_idx ON places (category);

-- Signalized intersections (used to score route "calmness")
CREATE TABLE IF NOT EXISTS traffic_signals (
  id          BIGSERIAL PRIMARY KEY,
  osm_id      BIGINT UNIQUE,
  geom        GEOGRAPHY(POINT, 4326) NOT NULL
);
CREATE INDEX IF NOT EXISTS traffic_signals_geom_gix ON traffic_signals USING GIST (geom);

-- Parking lots (stored as centroid points for quick proximity checks)
CREATE TABLE IF NOT EXISTS parking_lots (
  id          BIGSERIAL PRIMARY KEY,
  osm_id      BIGINT,
  osm_type    CHAR(1),
  name        TEXT,
  access      TEXT,
  capacity    INTEGER,
  geom        GEOGRAPHY(POINT, 4326) NOT NULL,
  UNIQUE (osm_type, osm_id)
);
CREATE INDEX IF NOT EXISTS parking_lots_geom_gix ON parking_lots USING GIST (geom);
