#!/bin/sh
# Vygeneruje sdílený klíč (keyfile) pro interní autentizaci uzlů clusteru.
# Klíč není součástí repozitáře, vzniká při prvním spuštění v pojmenovaném volume mongo-keyfile.
# Idempotence: existující neprázdný klíč se nepřepisuje (jinak by se uzly s daty
# po restartu navzájem neověřily).
set -eu

KEY=/key/keyfile

if [ -s "$KEY" ]; then
  echo "[keyfile] klíč už existuje, ponechávám jej"
else
  # 756 náhodných bajtů -> 1008 znaků base64 (MongoDB vyžaduje 6–1024 znaků base64)
  head -c 756 /dev/urandom | base64 -w0 > "$KEY"
  echo "[keyfile] vygenerován nový klíč"
fi

# mongod v oficiálním obrazu běží pod uživatelem mongodb (UID 999);
# klíč nesmí být čitelný pro ostatní, jinak jej mongod odmítne
chown 999:999 "$KEY"
chmod 400 "$KEY"
