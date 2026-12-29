#!/bin/sh
# Spustí dotazy ze souboru queries.txt (připojen do mongos jako /queries/queries.txt).
# Každý dotaz se spustí pod uživatelem uvedeným v řádku "// Uživatel:" daného dotazu.
# Výstup se vypisuje na obrazovku a zároveň ukládá do /tmp/vystupy.txt v kontejneru mongos.
#
# Použití:
#   docker compose exec mongos sh /scripts/run-queries.sh          # dotazy 1–14
#   docker compose exec mongos sh /scripts/run-queries.sh 4 7      # vybrané dotazy
#   docker compose cp mongos:/tmp/vystupy.txt ./vystupy.txt        # stažení výstupu (UTF-8)
set -u

QUERIES=/queries/queries.txt
OUT=/tmp/vystupy.txt

if [ $# -eq 0 ]; then
  set -- 1 2 3 4 5 6 7 8 9 10 11 12 13 14
fi
: > "$OUT"

for N in "$@"; do
  NN=$(printf '%02d' "$N")
  # text dotazu = řádky mezi značkou "// ===== DOTAZ NN =====" a značkou dalšího dotazu
  BLOCK=$(awk -v hdr="// ===== DOTAZ $NN =====" '
    $0 == hdr { on = 1; next }
    on && /^\/\/ ===== DOTAZ [0-9]+ =====/ { exit }
    on { print }
  ' "$QUERIES")

  if [ -z "$BLOCK" ]; then
    echo "Dotaz $NN v $QUERIES neexistuje" | tee -a "$OUT"
    continue
  fi

  ROLE=$(printf '%s\n' "$BLOCK" | sed -n 's#^// Uživatel: *##p' | head -n 1)
  case "$ROLE" in
    pid_reader) U=$MONGO_READER_USER; P=$MONGO_READER_PASSWORD ;;
    admin)      U=$MONGO_ROOT_USER;   P=$MONGO_ROOT_PASSWORD ;;
    *)
      echo "Dotaz $NN se provádí ručně podle postupu v queries.txt" | tee -a "$OUT"
      continue ;;
  esac

  {
    echo
    echo "######################################################################"
    echo "# DOTAZ $NN   (uživatel: $U)"
    echo "######################################################################"
    printf '%s\n' "$BLOCK" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}'
    echo "---------------------------- výstup ----------------------------------"
  } | tee -a "$OUT"

  # monotónní čas z /proc/uptime (nemění se při korekci hodin virtuálního stroje Dockeru)
  START=$(awk '{ printf "%d", $1 * 1000 }' /proc/uptime)
  # displayBatchSize: vypsat celý výsledek, ne jen prvních 20 dokumentů
  mongosh --quiet --username "$U" --password "$P" --authenticationDatabase admin pid \
    --eval "config.set('displayBatchSize', 300);
$BLOCK" 2>&1 | tee -a "$OUT"
  END=$(awk '{ printf "%d", $1 * 1000 }' /proc/uptime)
  echo "(doba běhu včetně připojení: $((END - START)) ms)" | tee -a "$OUT"
done

echo
echo "Výstup uložen do $OUT (stažení: docker compose cp mongos:$OUT ./vystupy.txt)"
