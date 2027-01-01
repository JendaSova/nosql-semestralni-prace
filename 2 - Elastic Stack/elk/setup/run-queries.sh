#!/bin/bash
# Spustí všechny dotazy ze souboru queries.txt (formát konzole Dev Tools) a vypíše jejich výstupy.
#   docker compose run --rm --entrypoint bash setup /setup/run-queries.sh > vystupy.txt
# Dotaz = řádek "GET|POST /cesta" + tělo JSON až po řádek "# Výstup:". Komentáře (#) se přeskočí.
set -uo pipefail
ES="http://elasticsearch:9200"
SOUBOR="${1:-/queries/queries.txt}"

posli() {
  echo "----- $1 $2"
  curl -s -u "elastic:${ELASTIC_PASSWORD}" -H "Content-Type: application/json" \
       -X "$1" "${ES}$2$( [[ "$2" == *\?* ]] && echo '&' || echo '?' )pretty" --data-binary "$3"
  echo
}

metoda=""; cesta=""; telo=""
while IFS= read -r radek || [ -n "$radek" ]; do
  radek="${radek%$'\r'}"
  if [[ "$radek" =~ ^#\ Dotaz\ [0-9]+ ]]; then
    echo; echo "=================== ${radek#\# }"
  elif [[ "$radek" =~ ^(GET|POST|PUT)\ (/.*)$ ]]; then
    metoda="${BASH_REMATCH[1]}"; cesta="${BASH_REMATCH[2]}"; telo=""
  elif [[ "$radek" == "# Výstup"* ]]; then
    [ -n "$metoda" ] && posli "$metoda" "$cesta" "$telo"
    metoda=""
  elif [ -n "$metoda" ] && [[ "$radek" != \#* ]]; then
    telo+="$radek"$'\n'
  fi
done < "$SOUBOR"
