#!/bin/sh
# Měření kompromisu latence a konzistence (PACELC, větev "Else": Latency vs. Consistency).
# Porovnává dobu potvrzení zápisu podle writeConcern:
#   w: 1         – potvrdí jen primární uzel shardu (rychlejší, zápis se může při výpadku ztratit)
#   w: "majority" – potvrdí většina členů shardu, 2 ze 3 (pomalejší, zápis přežije výpadek primárního)
# Použití: docker compose exec mongos sh /scripts/pacelc.sh [počet_zápisů]
# Uživatel pid_app; pomocná kolekce pacelc_test se na konci smaže.
set -eu

POCET=${1:-300}

mongosh --quiet --username "$MONGO_APP_USER" --password "$MONGO_APP_PASSWORD" \
  --authenticationDatabase admin pid --eval '
    const POCET = '"$POCET"';
    const c = db.pacelc_test;
    c.drop();
    c.insertOne({ zahrati: true }, { writeConcern: { w: "majority" } });

    function mer(wc) {
      const casy = [];
      for (let i = 0; i < POCET; i++) {
        const t = process.hrtime.bigint();
        c.insertOne({ i, wc: JSON.stringify(wc), cas: new Date() }, { writeConcern: wc });
        casy.push(Number(process.hrtime.bigint() - t) / 1e6);
      }
      casy.sort((a, b) => a - b);
      const q = p => casy[Math.min(casy.length - 1, Math.floor(p * casy.length))];
      return { writeConcern: JSON.stringify(wc), zapisu: POCET,
               median_ms: +q(0.5).toFixed(2), p95_ms: +q(0.95).toFixed(2),
               max_ms: +casy[casy.length - 1].toFixed(2) };
    }

    // střídání pořadí potlačí vliv zahřívání mezipaměti na výsledek
    const vysledky = [mer({ w: 1 }), mer({ w: "majority" }), mer({ w: 1 }), mer({ w: "majority" })];
    vysledky.forEach(v => printjson(v));
    c.drop();
  '
