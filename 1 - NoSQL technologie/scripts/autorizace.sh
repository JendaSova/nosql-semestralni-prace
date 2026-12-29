#!/bin/sh
# Ukázka autorizace: každý uživatel smí jen to, co mu dovoluje jeho role.
# Použití: docker compose exec mongos sh /scripts/autorizace.sh
#   pid_reader (read na pid)      – čtení projde, zápis je odmítnut
#   pid_app    (readWrite na pid) – zápis do pid projde, čtení databáze admin a správa clusteru odmítnuty
#   bez přihlášení                – žádný dotaz na data neprojde
set -u

zkus() {
  POPIS=$1; shift
  printf '%-58s ' "$POPIS"
  "$@" 2>&1 | tail -n 1
}

R="--username $MONGO_READER_USER --password $MONGO_READER_PASSWORD --authenticationDatabase admin"
A="--username $MONGO_APP_USER --password $MONGO_APP_PASSWORD --authenticationDatabase admin"

echo "=== $MONGO_READER_USER (role read) ==="
zkus "čtení: počet linek"                          mongosh --quiet $R pid --eval 'db.routes.countDocuments({})'
zkus "zápis: insertOne do routes"                  mongosh --quiet $R pid --eval 'db.routes.insertOne({_id:"Ltest"})'

echo "=== $MONGO_APP_USER (role readWrite) ==="
zkus "zápis: insert + delete v pomocné kolekci"    mongosh --quiet $A pid --eval 'db.auth_test.insertOne({x:1}); db.auth_test.drop()'
zkus "zápis neplatného dokumentu (validace)"       mongosh --quiet $A pid --eval 'db.routes.insertOne({_id:"Ltest", short_name:"X"})'
zkus "čtení uživatelů v databázi admin"            mongosh --quiet $A admin --eval 'db.system.users.countDocuments({})'
zkus "správa clusteru: sh.stopBalancer()"          mongosh --quiet $A admin --eval 'sh.stopBalancer()'

echo "=== bez přihlášení ==="
zkus "čtení: počet linek"                          mongosh --quiet pid --eval 'db.routes.countDocuments({})'
