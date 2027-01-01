#!/bin/bash
# Jednorázový import uložených objektů Kibany (dashboard, vizualizace, data views)
# ze souborů results/*.ndjson (export ze Stack Management -> Saved Objects -> Export).
#
# Idempotence: overwrite=true – objekty se stejným ID se při opakovaném importu přepíšou,
# nevzniknou duplicity. Pokud ve složce results žádný export není, skript skončí úspěšně
# (např. při prvním spuštění před vytvořením dashboardu).
set -euo pipefail

KIBANA="http://kibana:5601"
shopt -s nullglob
soubory=(/results/*.ndjson)

if [ ${#soubory[@]} -eq 0 ]; then
  echo "[dashboard-import] ve složce results není žádný soubor .ndjson, nic se neimportuje"
  exit 0
fi

for f in "${soubory[@]}"; do
  odpoved=$(curl -s -u "elastic:${ELASTIC_PASSWORD}" -H "kbn-xsrf: true" \
            -X POST "${KIBANA}/api/saved_objects/_import?overwrite=true" \
            --form "file=@${f}")
  if echo "$odpoved" | grep -q '"success":true'; then
    pocet=$(echo "$odpoved" | grep -o '"successCount":[0-9]*' | cut -d: -f2)
    echo "[dashboard-import] OK: $(basename "$f") – importováno objektů: ${pocet}"
  else
    echo "[dashboard-import] CHYBA při importu $(basename "$f"): $odpoved" >&2
    exit 1
  fi
done
