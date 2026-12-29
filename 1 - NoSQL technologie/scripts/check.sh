#!/bin/sh
# Kontrolní skript: stav clusteru, replikačních sad a rozložení dat na shardech a uzlech.
# Spuštění (z libovolného OS, běží uvnitř kontejneru mongos):
#   docker compose exec mongos sh /scripts/check.sh
set -eu

AUTH="--username $MONGO_ROOT_USER --password $MONGO_ROOT_PASSWORD --authenticationDatabase admin"

section() {
  echo
  echo "=================================================================="
  echo "$1"
  echo "=================================================================="
}

section "1) Shardy a balancer (mongos)"
mongosh --quiet $AUTH --eval '
  db.adminCommand({ listShards: 1 }).shards.forEach(s =>
    print(`${s._id.padEnd(10)} ${s.host}`));
  print(`balancer zapnutý: ${sh.getBalancerState()}, režim: ${sh.isBalancerRunning().mode}`);
'

section "2) Členové replikačních sad (stav, zpoždění replikace)"
for NAME in cfgrs shard1rs shard2rs shard3rs; do
  case $NAME in
    cfgrs) HOSTS="cfg1:27017,cfg2:27017,cfg3:27017" ;;
    *) N=${NAME#shard}; N=${N%rs}; HOSTS="shard$N-a:27017,shard$N-b:27017,shard$N-c:27017" ;;
  esac
  mongosh --quiet "mongodb://$HOSTS/?replicaSet=$NAME" $AUTH --eval '
    const s = rs.status();
    const primary = s.members.find(m => m.stateStr === "PRIMARY");
    print(`${s.set}:`);
    s.members.forEach(m => {
      const lag = primary && m.optimeDate ? (primary.optimeDate - m.optimeDate) / 1000 : "?";
      print(`  ${m.name.padEnd(16)} ${m.stateStr.padEnd(10)} health=${m.health}  lag=${lag} s`);
    });
  '
done

section "3) Počty dokumentů v databázi pid (přes mongos)"
mongosh --quiet $AUTH pid --eval '
  ["routes", "stops", "trips"].forEach(c =>
    print(`${c.padEnd(8)} ${String(db.getCollection(c).countDocuments({})).padStart(7)} dokumentů`));
'

section "4) Rozložení shardovaných kolekcí (\$shardedDataDistribution)"
mongosh --quiet $AUTH --eval '
  db.getSiblingDB("admin").aggregate([
    { $shardedDataDistribution: {} },
    { $match: { ns: { $regex: "^pid\\." } } },
    { $sort: { ns: 1 } }
  ]).forEach(d => {
    print(d.ns);
    d.shards.sort((a, b) => a.shardName.localeCompare(b.shardName)).forEach(s => print(
      `  ${s.shardName.padEnd(10)} dokumentů=${String(s.numOwnedDocuments).padStart(7)}` +
      `  velikost=${(s.ownedSizeBytes / 1048576).toFixed(1).padStart(6)} MB` +
      `  osiřelé=${s.numOrphanedDocs}`));
  });
'

section "5) Počty chunků na shardech (config.chunks)"
mongosh --quiet $AUTH --eval '
  const cfg = db.getSiblingDB("config");
  ["pid.trips", "pid.stops"].forEach(ns => {
    const coll = cfg.collections.findOne({ _id: ns });
    if (!coll) { print(`${ns}: není shardovaná`); return; }
    const parts = cfg.chunks.aggregate([
      { $match: { uuid: coll.uuid } },
      { $group: { _id: "$shard", chunky: { $sum: 1 } } },
      { $sort: { _id: 1 } }
    ]).toArray().map(x => `${x._id}=${x.chunky}`).join("  ");
    print(`${ns.padEnd(10)} klíč=${JSON.stringify(coll.key)}  chunky: ${parts}`);
  });
'

section "6) Počty dokumentů na jednotlivých uzlech (přímé připojení k uzlu)"
echo "Pozn.: přímý počet na uzlu zahrnuje i osiřelé dokumenty (po migraci chunku čekají na smazání)."
for N in 1 2 3; do
  for M in a b c; do
    HOST="shard$N-$M"
    mongosh --quiet "mongodb://$HOST:27017/pid?directConnection=true&readPreference=secondaryPreferred" $AUTH --eval '
      const role = db.hello().isWritablePrimary ? "PRIMARY" : "SECONDARY";
      const c = n => String(db.getCollection(n).countDocuments({})).padStart(6);
      print(`'"$HOST"'`.padEnd(10) + ` ${role.padEnd(10)} routes=${c("routes")}  stops=${c("stops")}  trips=${c("trips")}`);
    '
  done
done

section "7) Primární shard databáze pid (umístění neshardované kolekce routes)"
mongosh --quiet $AUTH --eval '
  const d = db.getSiblingDB("config").databases.findOne({ _id: "pid" });
  print(`databáze pid: primární shard = ${d ? d.primary : "?"}`);
'
