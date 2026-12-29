#!/bin/sh
# Stav jedné replikační sady (pro dotaz 15 – simulace výpadku).
# Použití: docker compose exec mongos sh /scripts/rs-stav.sh shard2rs
# Připojuje se přímo k členům sady; nedostupný uzel se vypíše jako "(not reachable/healthy)".
set -eu

RS=${1:-shard2rs}
case $RS in
  cfgrs) HOSTS="cfg1:27017,cfg2:27017,cfg3:27017" ;;
  shard1rs|shard2rs|shard3rs)
    N=${RS#shard}; N=${N%rs}
    HOSTS="shard$N-a:27017,shard$N-b:27017,shard$N-c:27017" ;;
  *) echo "Neznámá sada $RS (cfgrs, shard1rs, shard2rs, shard3rs)" >&2; exit 1 ;;
esac

echo "[$(date '+%H:%M:%S')] stav replikační sady $RS"
mongosh --quiet "mongodb://$HOSTS/?replicaSet=$RS&readPreference=primaryPreferred&serverSelectionTimeoutMS=20000" \
  --username "$MONGO_ROOT_USER" --password "$MONGO_ROOT_PASSWORD" --authenticationDatabase admin \
  --eval '
    const s = rs.status();
    s.members.forEach(m => print(
      `  ${m.name.padEnd(16)} ${m.stateStr.padEnd(26)} health=${m.health}` +
      `  priorita=${rs.conf().members.find(c => c.host === m.name).priority}` +
      (m.stateStr === "PRIMARY" ? `  primární od ${m.electionDate.toISOString()}` : "")));
    print(`  term (číslo volby): ${s.term}`);
  '
