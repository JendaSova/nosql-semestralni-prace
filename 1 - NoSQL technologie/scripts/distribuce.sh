#!/bin/sh
# Doložení distribuce dat výstupy sh.status() a db.collection.getShardDistribution()
# (doplňuje $shardedDataDistribution ze skriptu check.sh a dotazu 13).
# Spuštění (z libovolného OS, běží uvnitř kontejneru mongos):
#   docker compose exec mongos sh /scripts/distribuce.sh
set -eu

AUTH="--username $MONGO_ROOT_USER --password $MONGO_ROOT_PASSWORD --authenticationDatabase admin"

echo "=================================================================="
echo "1) sh.status() – shardy, balancer, databáze pid a chunky kolekcí"
echo "=================================================================="
# verbose: true vypíše i rozsahy jednotlivých chunků (shard key min/max a shard, na kterém chunk leží)
mongosh --quiet $AUTH --eval 'sh.status({ verbose: true })'

for C in trips stops; do
  echo
  echo "=================================================================="
  echo "2) db.$C.getShardDistribution() – dokumenty a velikost dat na shardech"
  echo "=================================================================="
  mongosh --quiet $AUTH pid --eval "db.$C.getShardDistribution()"
done
