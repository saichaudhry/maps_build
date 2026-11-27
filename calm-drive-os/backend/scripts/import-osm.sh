#!/usr/bin/env bash
# Download a Geofabrik extract, filter POIs / signals / parking with osmium
# (run via Docker), and load them into the PostGIS container.
#
# Usage: ./scripts/import-osm.sh [geofabrik-url]
# Env:   OSMIUM_IMAGE   (default iboates/osmium:latest)
#        PG_CONTAINER   (default calm-postgis)
#        PG_USER / PG_DB (default calm / calmdrive)
set -euo pipefail

PBF_URL="${1:-https://download.geofabrik.de/north-america/us/pennsylvania-latest.osm.pbf}"
OSMIUM_IMAGE="${OSMIUM_IMAGE:-iboates/osmium:latest}"
PG_CONTAINER="${PG_CONTAINER:-calm-postgis}"
PG_USER="${PG_USER:-calm}"
PG_DB="${PG_DB:-calmdrive}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_DIR="$SCRIPT_DIR/../osm_tmp"
mkdir -p "$TMP_DIR"
TMP_DIR="$(cd "$TMP_DIR" && pwd)"
PBF_FILE="$TMP_DIR/region.osm.pbf"

osmium() {
  docker run --rm --entrypoint osmium -v "$TMP_DIR:/data" -w /data "$OSMIUM_IMAGE" "$@"
}

psql_exec() {
  docker exec -i "$PG_CONTAINER" psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$PG_DB" "$@"
}

if [[ ! -s "$PBF_FILE" ]]; then
  echo "==> Downloading $PBF_URL"
  curl -fL --retry 3 -o "$PBF_FILE" "$PBF_URL"
fi

echo "==> Filtering with osmium ($OSMIUM_IMAGE)"
osmium tags-filter region.osm.pbf \
  nwr/shop=supermarket,convenience,greengrocer,bakery,butcher,hardware,doityourself,department_store,mall,dry_cleaning,laundry,pet,chemist \
  nwr/amenity=pharmacy,fuel,bank,atm,post_office,cafe,restaurant,fast_food,library,car_wash,charging_station \
  -o places.osm.pbf --overwrite
osmium tags-filter region.osm.pbf n/highway=traffic_signals -o signals.osm.pbf --overwrite
osmium tags-filter region.osm.pbf nwr/amenity=parking -o parking.osm.pbf --overwrite

EXPORT_OPTS=(--format=geojsonseq --format-option=print_record_separator=false --attributes=type,id --overwrite)
for layer in places signals parking; do
  osmium export "$layer.osm.pbf" "${EXPORT_OPTS[@]}" -o "$layer.geojsonseq"
done

load_layer() {
  local layer="$1" sql="$2"
  echo "==> Loading $layer"
  {
    echo "CREATE TEMP TABLE staging (doc JSONB);"
    # CSV mode with improbable quote/delimiter chars passes each line through verbatim.
    echo "COPY staging (doc) FROM STDIN WITH (FORMAT csv, QUOTE E'\\x01', DELIMITER E'\\x02');"
    cat "$TMP_DIR/$layer.geojsonseq"
    echo '\.'
    echo "$sql"
  } | psql_exec -q
}

GEOM="ST_PointOnSurface(ST_SetSRID(ST_GeomFromGeoJSON(doc->>'geometry'), 4326))::geography"
OSM_TYPE="left(doc->'properties'->>'@type', 1)"
OSM_ID="(doc->'properties'->>'@id')::bigint"

load_layer places "
TRUNCATE places;
INSERT INTO places (osm_type, osm_id, name, category, brand, tags, geom)
SELECT $OSM_TYPE, $OSM_ID,
  doc->'properties'->>'name',
  COALESCE(
    CASE doc->'properties'->>'shop'
      WHEN 'supermarket' THEN 'grocery'
      WHEN 'greengrocer' THEN 'grocery'
      WHEN 'chemist' THEN 'pharmacy'
      WHEN 'doityourself' THEN 'hardware'
      ELSE doc->'properties'->>'shop' END,
    doc->'properties'->>'amenity'),
  doc->'properties'->>'brand',
  doc->'properties',
  $GEOM
FROM staging
WHERE doc ? 'geometry'
ON CONFLICT (osm_type, osm_id) DO NOTHING;
ANALYZE places;"

load_layer signals "
TRUNCATE traffic_signals;
INSERT INTO traffic_signals (osm_id, geom)
SELECT $OSM_ID, $GEOM FROM staging
WHERE doc ? 'geometry'
ON CONFLICT (osm_id) DO NOTHING;
ANALYZE traffic_signals;"

load_layer parking "
TRUNCATE parking_lots;
INSERT INTO parking_lots (osm_type, osm_id, name, access, capacity, geom)
SELECT $OSM_TYPE, $OSM_ID,
  doc->'properties'->>'name',
  doc->'properties'->>'access',
  CASE WHEN doc->'properties'->>'capacity' ~ '^[0-9]+$'
       THEN (doc->'properties'->>'capacity')::int END,
  $GEOM
FROM staging
WHERE doc ? 'geometry'
ON CONFLICT (osm_type, osm_id) DO NOTHING;
ANALYZE parking_lots;"

psql_exec -c "SELECT 'places' t, count(*) FROM places UNION ALL SELECT 'traffic_signals', count(*) FROM traffic_signals UNION ALL SELECT 'parking_lots', count(*) FROM parking_lots;"
echo "==> Done."
