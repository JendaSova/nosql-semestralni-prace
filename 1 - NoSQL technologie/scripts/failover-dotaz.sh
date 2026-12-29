#!/bin/sh
# Čtení a zápis přes mongos během simulace výpadku (dotaz 15).
# Použití: docker compose exec mongos sh /scripts/failover-dotaz.sh
#
# 1) čtení: počet spojů podle shardu, na kterém leží (dotaz jde na všechny shardy)
# 2) čtení: neshardovaná kolekce routes (leží jen na primárním shardu databáze, shard2rs)
# 3) zápis: vložení záznamu do pomocné kolekce failover_log s writeConcern majority
#    (kolekce vznikne na primárním shardu shard2rs, kterého se výpadek týká)
# Uživatel pid_app (role readWrite), pomocná kolekce nemá validaci a lze ji smazat.
set -eu

echo "[$(date '+%H:%M:%S')] čtení a zápis přes mongos"
mongosh --quiet --username "$MONGO_APP_USER" --password "$MONGO_APP_PASSWORD" \
  --authenticationDatabase admin pid --eval '
    const cas = (f) => { const t = Date.now(); try { return [f(), Date.now() - t]; }
                         catch (e) { return ["CHYBA: " + e.message, Date.now() - t]; } };

    const [spoje, t1] = cas(() => db.trips.aggregate([
      { $count: "spoju" }
    ], { maxTimeMS: 20000 }).toArray()[0].spoju);
    print(`  čtení trips (všechny shardy):     ${spoje}  (${t1} ms)`);

    const [linky, t2] = cas(() => db.routes.countDocuments({}, { maxTimeMS: 20000 }));
    print(`  čtení routes (primární shard):    ${linky}  (${t2} ms)`);

    const [zapis, t3] = cas(() => db.failover_log.insertOne(
      { cas: new Date(), poznamka: "test zápisu během simulace výpadku" },
      { writeConcern: { w: "majority", wtimeout: 20000 } }).acknowledged);
    print(`  zápis failover_log (w:majority):  ${zapis}  (${t3} ms)`);

    print(`  záznamů ve failover_log celkem:   ${db.failover_log.countDocuments({})}`);
  '
