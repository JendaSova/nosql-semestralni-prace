#!/bin/sh
# Import dat do databáze pid přes mongos jako aplikační uživatel (role readWrite).
#
# Idempotence: počet dokumentů v kolekci se porovná s počtem řádků (dokumentů) v souboru.
#   - shoda          -> kolekce je kompletní, import se přeskočí
#   - prázdná        -> import
#   - jiný počet     -> předchozí import nedoběhl, kolekce se vyprázdní a importuje znovu
# Režim upsert nelze použít: u shardované kolekce musí filtr upsertu obsahovat celý shard key,
# mongoimport ale hledá jen podle _id.
set -eu

HOST=mongos
PORT=27017
DB=pid

# heslo se předává parametrem jen uvnitř jednorázového kontejneru, hodnota pochází z .env
mongo_eval() {
  mongosh --quiet --host "$HOST" --port "$PORT" \
    --username "$MONGO_APP_USER" --password "$MONGO_APP_PASSWORD" \
    --authenticationDatabase admin "$DB" --eval "$1"
}

for COLL in routes stops trips; do
  FILE="/import/${COLL}.jsonl.gz"
  if [ ! -f "$FILE" ]; then
    echo "[import] chybí soubor $FILE" >&2
    exit 1
  fi

  EXPECTED=$(gzip -dc "$FILE" | wc -l | tr -d ' ')
  CURRENT=$(mongo_eval "db.${COLL}.countDocuments({})")

  if [ "$CURRENT" -eq "$EXPECTED" ]; then
    echo "[import] ${COLL}: kompletní (${CURRENT} dokumentů), přeskakuji"
    continue
  fi

  if [ "$CURRENT" -ne 0 ]; then
    echo "[import] ${COLL}: neúplná data (${CURRENT}/${EXPECTED}), mažu a importuji znovu"
    mongo_eval "db.${COLL}.deleteMany({})" > /dev/null
  fi

  echo "[import] ${COLL}: importuji ${EXPECTED} dokumentů ze souboru ${FILE}"
  gzip -dc "$FILE" | mongoimport --host "$HOST" --port "$PORT" \
    --username "$MONGO_APP_USER" --password "$MONGO_APP_PASSWORD" \
    --authenticationDatabase admin \
    --db "$DB" --collection "$COLL" \
    --numInsertionWorkers 4 --stopOnError --quiet

  CURRENT=$(mongo_eval "db.${COLL}.countDocuments({})")
  if [ "$CURRENT" -ne "$EXPECTED" ]; then
    echo "[import] ${COLL}: po importu ${CURRENT} dokumentů, očekáváno ${EXPECTED}" >&2
    exit 1
  fi
  echo "[import] ${COLL}: hotovo (${CURRENT} dokumentů)"
done
