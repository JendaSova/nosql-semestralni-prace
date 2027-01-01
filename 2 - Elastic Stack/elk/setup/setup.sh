#!/bin/bash
# Jednorázové nastavení zabezpečení Elasticsearch (služba setup v docker-compose.yml).
# Spouští se po startu Elasticsearch (healthcheck) a před Logstashem a Kibanou.
#
#  1) heslo vestavěného uživatele elastic   (podle ELASTIC_PASSWORD z .env)
#  2) heslo vestavěného uživatele kibana_system (podle KIBANA_SYSTEM_PASSWORD z .env)
#  3) role logstash_writer: zápis jen do indexů fve, pocasi, ceny + správa šablon indexů
#  4) uživatel logstash_internal s rolí logstash_writer (heslo LOGSTASH_INTERNAL_PASSWORD z .env)
#
# Idempotence: všechny volání API jsou typu "nastav na hodnotu" (PUT role/uživatele, změna hesla
# na hodnotu z .env); opakované spuštění tedy nic nezdvojí a jen srovná stav s .env.
set -euo pipefail

ES="http://elasticsearch:9200"

# volání API jako elastic; při jiném stavovém kódu než 200 skript skončí chybou
api() {
  local metoda=$1 cesta=$2 telo=$3 popis=$4
  local odpoved kod
  odpoved=$(curl -s -u "elastic:${ELASTIC_PASSWORD}" -H "Content-Type: application/json" \
            -X "$metoda" "${ES}${cesta}" -d "$telo" -w $'\n%{http_code}')
  kod=$(echo "$odpoved" | tail -n 1)
  if [ "$kod" != "200" ]; then
    echo "[setup] CHYBA ($kod): $popis" >&2
    echo "$odpoved" | head -n -1 >&2
    exit 1
  fi
  echo "[setup] OK: $popis"
}

api POST "/_security/user/elastic/_password" \
  "{\"password\": \"${ELASTIC_PASSWORD}\"}" \
  "heslo uživatele elastic"

api POST "/_security/user/kibana_system/_password" \
  "{\"password\": \"${KIBANA_SYSTEM_PASSWORD}\"}" \
  "heslo uživatele kibana_system"

# Role pro Logstash:
#  cluster monitor               – Logstash ověřuje verzi a stav clusteru
#  cluster manage_index_templates – Logstash nahrává composable šablony (manage_template => true)
#  indices fve, pocasi, ceny:
#    create_index                – první zápis index vytvoří (podle šablony)
#    create_doc, index           – vložení a přepsání dokumentu s vlastním _id (action => "index")
#    view_index_metadata         – kontrola existence indexu
api PUT "/_security/role/logstash_writer" '{
  "cluster": ["monitor", "manage_index_templates"],
  "indices": [
    {
      "names": ["fve", "pocasi", "ceny"],
      "privileges": ["create_index", "create_doc", "index", "view_index_metadata"]
    }
  ]
}' "role logstash_writer"

api PUT "/_security/user/logstash_internal" "{
  \"password\": \"${LOGSTASH_INTERNAL_PASSWORD}\",
  \"roles\": [\"logstash_writer\"],
  \"full_name\": \"Logstash – import dat FVE, počasí a cen\"
}" "uživatel logstash_internal"

echo "[setup] hotovo"
