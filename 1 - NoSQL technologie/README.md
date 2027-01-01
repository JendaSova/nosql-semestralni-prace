# 1. část – MongoDB: shardovaný cluster nad jízdními řády PID

## Obsah

1. [Úvod](#úvod)
2. [Architektura](#architektura)
3. [Popis docker-compose.yml](#popis-docker-composeyml)
4. [Případ užití](#případ-užití)
5. [Výhody a nevýhody](#výhody-a-nevýhody)
6. [CAP teorém a PACELC](#cap-teorém-a-pacelc)
7. [Další specifika](#další-specifika)
8. [Dataset](#dataset)
9. [Dotazy](#dotazy)
10. [Závěr](#závěr)
11. [Prohlášení o použití AI](#prohlášení-o-použití-ai)
12. [Zdroje](#zdroje)

## Úvod

Práce popisuje nasazení dokumentové databáze **MongoDB 9.0.4** jako shardovaného clusteru v Dockeru a jeho
využití pro analýzu jízdních řádů **Pražské integrované dopravy (PID)**. Data pocházejí z otevřených dat PID
ve formátu GTFS (17.–30. 11. 2026) a jsou převedena do tří kolekcí: linky (`routes`), zastávky (`stops`)
a spoje s vnořenými zastaveními (`trips`).

Čtenář se dozví:

- jak je cluster složen (3 shardy po 3 členech, replikační sada config serverů, směrovač `mongos`) a proč,
- jak se automaticky inicializuje jedním příkazem `docker compose up -d`, včetně zabezpečení, validace
  schématu, shardingu a importu dat, a proč je inicializace idempotentní,
- jak byl zvolen shard key a jak jsou data skutečně rozložena na shardy,
- jaké garance nasazení poskytuje podle CAP a PACELC, doložené měřením latence a simulací výpadku,
- 15 navazujících dotazů nad sítí PID (agregace, `$lookup`, geoprostorové dotazy, okenní funkce, práce
  s clusterem) s výstupy a interpretací,
- výsledky analýzy dat v Pythonu (notebook `data/analyza_dat.ipynb`).

**Co součástí práce není** (a proč):

- **Šifrování přenosu (TLS)** – komunikace probíhá jen uvnitř sítě Docker na jednom počítači a porty jsou
  zveřejněné pouze na `127.0.0.1`; správa certifikátů by zvýšila složitost bez přínosu pro výuku.
- **Více datových center a geografická distribuce členů sad** – všechny uzly běží na jednom hostiteli,
  takže výpadek hostitele je výpadkem celého clusteru. Cílem je demonstrovat mechanismy, ne produkční dostupnost.
- **Monitoring a zálohování** (např. Prometheus exporter, `mongodump`, snapshoty volumes) – nad rámec zadání.
- **Real-time data PID** (polohy vozidel, zpoždění) – práce pracuje se statickým jízdním řádem; GTFS
  Realtime by vyžadoval průběžný import a jiný datový model (časové řady).
- **Vrstva aplikace** – dotazy se spouštějí přímo v `mongosh`, nad databází není postavená webová aplikace.

## Architektura

### Schéma a popis architektury

![Schéma architektury](img/architektura.png)

Cluster tvoří 13 databázových procesů v samostatných kontejnerech a jedno webové rozhraní:

| Komponenta | Kontejnery | Úloha |
|---|---|---|
| config servery – sada `cfgrs` | `cfg1`, `cfg2`, `cfg3` | metadata clusteru: seznam shardů, rozsahy chunků (`config.chunks`), uživatelé clusteru |
| shard 1 – sada `shard1rs` | `shard1-a`, `shard1-b`, `shard1-c` | data, primární uzel + 2 sekundární |
| shard 2 – sada `shard2rs` | `shard2-a`, `shard2-b`, `shard2-c` | data + primární shard databáze `pid` (neshardovaná kolekce `routes`) |
| shard 3 – sada `shard3rs` | `shard3-a`, `shard3-b`, `shard3-c` | data |
| směrovač | `mongos` | jediný vstupní bod pro klienty, směruje dotazy podle shard key a metadat |
| webové rozhraní | `compass-web` | prohlížení dat (MongoDB Compass ve webové verzi), jen čtení |

Klient (mongosh, Compass Web, import) se připojuje **vždy jen k `mongos`**. Mongos si z config serverů načte
směrovací tabulku (které rozsahy hodnot shard key leží na kterém shardu) a dotaz pošle buď na jediný shard
(dotaz obsahuje shard key), nebo na všechny a výsledky sloučí. Zápis jde na primární uzel příslušného shardu,
ten ho zapíše do oplogu a sekundární uzly ho z oplogu asynchronně přebírají.

Architektura odpovídá **minimální doporučené produkční topologii** shardovaného clusteru MongoDB (3členné
replikační sady pro shardy i config servery). Odlišnosti od produkčního nasazení (vše na jednom hostiteli,
jeden mongos, žádné TLS) jsou popsány v kapitole [Další specifika](#další-specifika).

**Použité obrazy:**

| Obraz | Verze | Proč |
|---|---|---|
| `mongo` (oficiální obraz Docker Hub) | `9.0.4` | oficiální obraz udržovaný Dockerem a MongoDB, obsahuje `mongod`, `mongos`, `mongosh` i `mongoimport`, takže všechny databázové i jednorázové služby používají jediný obraz |
| `haohanyang/compass-web` (komunitní) | `0.5.1` | webová verze MongoDB Compass doporučená zadáním; oficiální webový Compass jako samostatný obraz neexistuje |

**Volba verze:** tabulka v zadání (stav k 1. 10. 2026) uvádí MongoDB 8.3 jako aktuální a 8.0 jako nejstarší
přípustnou verzi. Dne 29. 9. 2026 vyšla nová major verze 9.0 (používá ji i cvičení, `mongo:9.0.2`) a
nejnovější opravná verze v době vzniku práce je 9.0.4 (13. 10. 2026). Verze 9.0.4 splňuje obě podmínky:
je novější než 8.0 a patří do aktuální major verze.

### Specifika konfigurace

#### Cluster (minimálně 1)

Řešení používá **jeden shardovaný cluster**. Data všech tří kolekcí spolu souvisejí (spoje odkazují na linky
a zastávky) a dotazy je spojují přes `$lookup`, který funguje jen v rámci jednoho clusteru. Druhý cluster by
dával smysl jen pro geografické oddělení dat nebo jinou úroveň zabezpečení, což případ užití nevyžaduje.

#### Uzly (minimálně 3)

Celkem **13 databázových uzlů**: 9 datových (3 shardy × 3 členové), 3 config servery a 1 mongos.
Každá replikační sada má 3 členy, protože je to nejmenší počet, který **snese výpadek jednoho člena a stále
má většinu** (2 ze 3) pro volbu primárního uzlu a pro potvrzení zápisu `w: "majority"`. Dva členové by při
výpadku jednoho většinu neměli, čtyři by nesnesli výpadek dvou o nic lépe než tři (většina ze 4 jsou 3).
Config servery musí být podle MongoDB replikační sada (od verze 3.4 nelze použít samostatné config servery).
Mongos je bezstavový, jeden stačí – v produkci by jich běželo více (typicky na aplikačních serverech).

První člen každé sady (`*-a`) má **prioritu 2**, ostatní 1. Po startu se tak primárním uzlem stane vždy
uzel, na kterém běží inicializační skript (potřebné kvůli výjimce localhost, viz Zabezpečení), a po výpadku
a návratu si roli PRIMARY vezme zpět (ověřeno v dotazu 15).

#### Sharding (minimálně 3)

Data jsou rozdělena do **3 shardů** (`shard1rs`, `shard2rs`, `shard3rs`). Shardované jsou dvě kolekce:

| Kolekce | Shard key | Velikost chunku | Zdůvodnění |
|---|---|---|---|
| `trips` (85 952 dok., ~320 MB) | `{ route_id: "hashed", _id: 1 }` | 8 MB | hash linky rozprostře linky rovnoměrně, dotaz na linku jde na 1 shard, `_id` dovolí rozdělit i velkou linku |
| `stops` (19 941 dok., ~5 MB) | `{ _id: "hashed" }` | 1 MB | rovnoměrné rozložení; dotazy jsou hlavně geografické, takže lepší cílení klíčem nehrozí |
| `routes` (871 dok.) | – (neshardovaná) | – | malý číselník, leží celý na primárním shardu databáze – shard2rs je nastaven pevně v `scripts/init-cluster.js` (krok 5: `enableSharding` s `primaryShard`), jinak by ho MongoDB volil automaticky podle objemu dat a mezi čistými starty by se lišil |

Volba shard key pro `trips` je doložena metrikami `analyzeShardKey` v [dotazu 12](#dotaz-12): rozsahový klíč
`{ _id: 1 }` je monotónní (všechny nové zápisy by šly na jeden shard), samotný `{ route_id: "hashed" }` má jen
871 hodnot a nejčastější hodnota pokrývá 1 276 spojů. Zvolený složený klíč má kardinalitu 85 952 a není monotónní.
Hashovaný prefix zároveň vyřešil problém výchozí velikosti chunku (128 MB): při shardování prázdné kolekce
s hashovaným prefixem MongoDB vytvoří počáteční rozsahy na všech shardech, takže data se rozkládají už při
importu. Velikost chunku je přesto zmenšena příkazem `configureCollectionBalancing` (v `scripts/init-cluster.js`):
balancer od verze 7.0 vyrovnává **objem dat** a zasáhne, když rozdíl mezi shardy přesáhne trojnásobek velikosti
chunku. S 8 MB je práh 24 MB, tj. asi 7 % objemu kolekce `trips`; s výchozími 128 MB by práh (384 MB) byl větší
než celá kolekce a balancer by nikdy nezasáhl. U `stops` (~5 MB) je zvoleno minimum 1 MB.

**Indexy** (vytváří je `scripts/init-cluster.js`, `createIndex` je idempotentní):

| Kolekce | Index | Využití |
|---|---|---|
| `trips` | `{ route_id: "hashed", _id: 1 }` (index shard key) | cílené dotazy podle linky (dotazy 5, 10, 14) |
| `trips` | `{ "stop_times.stop_id": 1 }` (multikey) | hledání spojů projíždějících zastávkou (dotaz 7) |
| `stops` | `{ _id: "hashed" }` (index shard key) | rozložení na shardy |
| `stops` | `{ location: "2dsphere" }` | geoprostorové dotazy `$geoNear` (dotazy 6, 7) |
| `stops` | `{ zones: 1 }` (multikey) | filtrování a seskupení podle tarifního pásma |
| `routes` | `{ route_type: 1, short_name: 1 }` | výběr linek podle druhu dopravy (dotaz 5) |

Indexy jsou dostačující, protože objem dat je malý (desítky tisíc dokumentů na shard) a analytické dotazy stejně
zpracovávají většinu kolekce (`$unwind` přes všechna zastavení dne). Index na `service_dates` nebyl vytvořen:
pracovní den vybere asi 60 % spojů, takže index by procházení kolekce neušetřil. Index na `headsign` chybí záměrně,
aby dotaz 14 ukázal rozdíl mezi cíleným dotazem a procházením kolekce na všech shardech.

#### Replikace (minimálně 3)

Každý shard je **replikační sada o 3 členech** (primární + 2 sekundární), tj. každý dokument existuje ve 3 kopiích
(replikační faktor 3). Config servery mají také 3 kopie metadat. Sekundární uzly asynchronně přebírají operace
z oplogu primárního uzlu. Tři kopie stačí, protože:

- snesou výpadek libovolného jednoho uzlu v každém shardu bez ztráty dostupnosti zápisu (ověřeno v dotazu 15),
- s výchozím `writeConcern: { w: "majority", j: true }` je potvrzený zápis uložen na disku aspoň 2 uzlů,
  takže přežije i výpadek primárního uzlu hned po potvrzení,
- data jsou statický jízdní řád, který lze kdykoli znovu naimportovat ze souboru, takže vyšší replikační faktor
  (5 členů) by zvýšil paměťové nároky bez odpovídajícího přínosu.

Zpoždění replikace (replication lag) ukazuje kontrolní skript (sekce 2 výstupu níže). Počítá se jako rozdíl času
poslední operace v oplogu primárního a sekundárního uzlu. Bez zápisů se tento čas posouvá jen pravidelným
prázdným zápisem primárního uzlu (každých 10 s) a sekundární uzly ho hlásí s heartbeatem, proto se v klidovém
stavu zobrazuje 0–10 s, i když sekundární uzly ve skutečnosti nic nedohánějí. Shodné počty dokumentů na všech
třech členech každého shardu (sekce 6) potvrzují, že repliky jsou kompletní.

#### Perzistence dat (minimálně 3)

MongoDB používá úložiště **WiredTiger**:

- **Primární paměť (RAM):** každý `mongod` má mezipaměť WiredTiger omezenou na 0,25 GB
  (`--wiredTigerCacheSizeGB`, proměnná `MONGO_CACHE_GB`). V ní se drží často čtené dokumenty a indexy
  v nekomprimované podobě. Zbytek dat čte z disku přes souborovou mezipaměť operačního systému.
- **Sekundární paměť (disk):** data a indexy jsou uložené komprimovaně (výchozí komprese snappy) v pojmenovaných
  volumes (`shardX-Y-data` → `/data/db`, `cfgN-data` → `/data/configdb`). Každá změna se nejprve zapíše do
  **žurnálu** (write-ahead log) a každých 60 s se provede **checkpoint** – konzistentní snímek dat na disku.
  Po pádu procesu se data obnoví z posledního checkpointu a žurnálu.
- **Perzistence na 3 shardech:** každý shard má svá data na vlastních třech volumes, celkem 9 datových volumes
  + 3 volumes config serverů.
- **Načítání a ukládání dat:** služba `data-import` načte soubory `data/*.jsonl.gz` (rozbalí je `gzip`)
  a přes `mongoimport` je zapíše přes `mongos` do kolekcí; mongos každý dokument podle shard key pošle na správný
  shard. Čtení probíhá přes mongos, ve výchozím stavu z primárních uzlů (`readPreference: primary`).
- `docker compose down` kontejnery smaže, ale volumes (data, keyfile) zůstanou – po `up -d` se cluster obnoví
  a import se přeskočí. `docker compose down -v` smaže i volumes a další start začne od nuly.

#### Distribuce dat

Shrnutí: dokument kolekce `trips` nebo `stops` přijde do `mongos`, ten z hodnoty shard key spočítá hash, podle
směrovací tabulky z config serverů určí chunk a shard a dokument zapíše na **primární uzel** tohoto shardu.
Primární uzel změnu zapíše do žurnálu a oplogu, oba sekundární uzly ji převezmou a po potvrzení většinou
(2 ze 3) mongos potvrdí zápis klientovi. Dokumenty kolekce `routes` (neshardovaná) jdou vždy na shard2rs.
Čtení se směruje stejně: dotaz s `route_id` jde na jeden shard, ostatní na všechny tři.

Rozložení dat po importu dokládá kontrolní skript `scripts/check.sh` (spuštění:
`docker compose exec mongos sh /scripts/check.sh`) – stav shardů a balanceru, stav členů sad a zpoždění replikace,
počty dokumentů, `$shardedDataDistribution`, počty chunků a **počty dokumentů na každém z 9 uzlů**:

```
==================================================================
1) Shardy a balancer (mongos)
==================================================================
shard1rs   shard1rs/shard1-a:27017,shard1-b:27017,shard1-c:27017
shard2rs   shard2rs/shard2-a:27017,shard2-b:27017,shard2-c:27017
shard3rs   shard3rs/shard3-a:27017,shard3-b:27017,shard3-c:27017
balancer zapnutý: true, režim: full

==================================================================
2) Členové replikačních sad (stav, zpoždění replikace)
==================================================================
cfgrs:
  cfg1:27017       PRIMARY    health=1  lag=0 s
  cfg2:27017       SECONDARY  health=1  lag=1 s
  cfg3:27017       SECONDARY  health=1  lag=1 s
shard1rs:
  shard1-a:27017   PRIMARY    health=1  lag=0 s
  shard1-b:27017   SECONDARY  health=1  lag=10 s
  shard1-c:27017   SECONDARY  health=1  lag=10 s
shard2rs:
  shard2-a:27017   PRIMARY    health=1  lag=0 s
  shard2-b:27017   SECONDARY  health=1  lag=0 s
  shard2-c:27017   SECONDARY  health=1  lag=0 s
shard3rs:
  shard3-a:27017   PRIMARY    health=1  lag=0 s
  shard3-b:27017   SECONDARY  health=1  lag=10 s
  shard3-c:27017   SECONDARY  health=1  lag=10 s

==================================================================
3) Počty dokumentů v databázi pid (přes mongos)
==================================================================
routes       871 dokumentů
stops      19941 dokumentů
trips      85952 dokumentů

==================================================================
4) Rozložení shardovaných kolekcí ($shardedDataDistribution)
==================================================================
pid.stops
  shard1rs   dokumentů=   6666  velikost=   1.7 MB  osiřelé=0
  shard2rs   dokumentů=   6723  velikost=   1.8 MB  osiřelé=0
  shard3rs   dokumentů=   6552  velikost=   1.7 MB  osiřelé=0
pid.trips
  shard1rs   dokumentů=  28536  velikost= 114.8 MB  osiřelé=0
  shard2rs   dokumentů=  29942  velikost= 109.1 MB  osiřelé=0
  shard3rs   dokumentů=  27474  velikost=  99.6 MB  osiřelé=0

==================================================================
5) Počty chunků na shardech (config.chunks)
==================================================================
pid.trips  klíč={"route_id":"hashed","_id":1}  chunky: shard1rs=1  shard2rs=1  shard3rs=1
pid.stops  klíč={"_id":"hashed"}  chunky: shard1rs=1  shard2rs=1  shard3rs=1

==================================================================
6) Počty dokumentů na jednotlivých uzlech (přímé připojení k uzlu)
==================================================================
Pozn.: přímý počet na uzlu zahrnuje i osiřelé dokumenty (po migraci chunku čekají na smazání).
shard1-a   PRIMARY    routes=     0  stops=  6666  trips= 28536
shard1-b   SECONDARY  routes=     0  stops=  6666  trips= 28536
shard1-c   SECONDARY  routes=     0  stops=  6666  trips= 28536
shard2-a   PRIMARY    routes=   871  stops=  6723  trips= 29942
shard2-b   SECONDARY  routes=   871  stops=  6723  trips= 29942
shard2-c   SECONDARY  routes=   871  stops=  6723  trips= 29942
shard3-a   PRIMARY    routes=     0  stops=  6552  trips= 27474
shard3-b   SECONDARY  routes=     0  stops=  6552  trips= 27474
shard3-c   SECONDARY  routes=     0  stops=  6552  trips= 27474

==================================================================
7) Primární shard databáze pid (umístění neshardované kolekce routes)
==================================================================
databáze pid: primární shard = shard2rs
```

Zadání požaduje doložit distribuci také výstupy `sh.status()` a `db.collection.getShardDistribution()`.
Oba vypisuje skript `scripts/distribuce.sh` (spuštění: `docker compose exec mongos sh /scripts/distribuce.sh`).
Výstup pochází z čistého startu (`docker compose down -v` a `up -d`), spuštěn přibližně 5 hodin po importu.

**`sh.status({ verbose: true })`** – reprezentativní část (stav balanceru a databáze `pid`; úvodní výpis shardů
a `shardedDataDistribution` se shoduje s výstupem `check.sh` výše):

```
balancer
{
  'Currently enabled': 'yes',
  'Currently running': 'no',
  'Failed balancer rounds in last 5 attempts': 0,
  'Migration Results for the last 24 hours': { '2': 'Success' }
}
---
databases
[
  {
    database: { _id: 'config', primary: 'config', partitioned: true },
    collections: {
      'config.system.sessions': {
        shardKey: { _id: 1 },
        unique: false,
        balancing: true,
        allowMigrations: true,
        chunkMetadata: [ { shard: 'shard1rs', nChunks: 1 } ],
        chunks: [
          { min: { _id: MinKey() }, max: { _id: MaxKey() }, 'on shard': 'shard1rs', 'last modified': Timestamp({ t: 1, i: 0 }) }
        ],
        tags: []
      }
    }
  },
  {
    database: {
      _id: 'pid',
      primary: 'shard2rs',
      version: {
        uuid: UUID('17905903-947f-4fd9-9175-b63c40e1e353'),
        timestamp: Timestamp({ t: 1798795636, i: 141 }),
        lastMod: 1
      }
    },
    collections: {
      'pid.stops': {
        shardKey: { _id: 'hashed' },
        unique: false,
        balancing: true,
        allowMigrations: true,
        chunkMetadata: [
          { shard: 'shard1rs', nChunks: 1 },
          { shard: 'shard2rs', nChunks: 1 },
          { shard: 'shard3rs', nChunks: 1 }
        ],
        chunks: [
          { min: { _id: MinKey() }, max: { _id: Long('-3074457345618258602') }, 'on shard': 'shard3rs', 'last modified': Timestamp({ t: 1, i: 0 }) },
          { min: { _id: Long('-3074457345618258602') }, max: { _id: Long('3074457345618258602') }, 'on shard': 'shard1rs', 'last modified': Timestamp({ t: 1, i: 1 }) },
          { min: { _id: Long('3074457345618258602') }, max: { _id: MaxKey() }, 'on shard': 'shard2rs', 'last modified': Timestamp({ t: 1, i: 2 }) }
        ],
        tags: []
      },
      'pid.trips': {
        shardKey: { route_id: 'hashed', _id: 1 },
        unique: false,
        balancing: true,
        allowMigrations: true,
        chunkMetadata: [
          { shard: 'shard1rs', nChunks: 1 },
          { shard: 'shard2rs', nChunks: 1 },
          { shard: 'shard3rs', nChunks: 1 }
        ],
        chunks: [
          { min: { route_id: MinKey(), _id: MinKey() }, max: { route_id: Long('-2213258498804773463'), _id: '618_400_260901' }, 'on shard': 'shard3rs', 'last modified': Timestamp({ t: 3, i: 2 }) },
          { min: { route_id: Long('-2213258498804773463'), _id: '618_400_260901' }, max: { route_id: Long('3074457345618258602'), _id: MinKey() }, 'on shard': 'shard1rs', 'last modified': Timestamp({ t: 3, i: 1 }) },
          { min: { route_id: Long('3074457345618258602'), _id: MinKey() }, max: { route_id: MaxKey(), _id: MaxKey() }, 'on shard': 'shard2rs', 'last modified': Timestamp({ t: 1, i: 2 }) }
        ],
        tags: []
      }
    }
  }
]
```

**`db.trips.getShardDistribution()` a `db.stops.getShardDistribution()`:**

```
==================================================================
2) db.trips.getShardDistribution() – dokumenty a velikost dat na shardech
==================================================================
Shard shard1rs at shard1rs/shard1-a:27017,shard1-b:27017,shard1-c:27017
{
  data: '114.79MiB',
  docs: 28536,
  chunks: 1,
  'estimated data per chunk': '114.79MiB',
  'estimated docs per chunk': 28536
}
---
Shard shard3rs at shard3rs/shard3-a:27017,shard3-b:27017,shard3-c:27017
{
  data: '99.56MiB',
  docs: 27474,
  chunks: 1,
  'estimated data per chunk': '99.56MiB',
  'estimated docs per chunk': 27474
}
---
Shard shard2rs at shard2rs/shard2-a:27017,shard2-b:27017,shard2-c:27017
{
  data: '109.14MiB',
  docs: 29942,
  chunks: 1,
  'estimated data per chunk': '109.14MiB',
  'estimated docs per chunk': 29942
}
---
Totals
{
  data: '323.5MiB',
  docs: 85952,
  chunks: 3,
  'Shard shard1rs': [
    '35.48 % data',
    '33.19 % docs in cluster',
    '4KiB avg obj size on shard'
  ],
  'Shard shard3rs': [
    '30.77 % data',
    '31.96 % docs in cluster',
    '3KiB avg obj size on shard'
  ],
  'Shard shard2rs': [
    '33.73 % data',
    '34.83 % docs in cluster',
    '3KiB avg obj size on shard'
  ]
}

==================================================================
2) db.stops.getShardDistribution() – dokumenty a velikost dat na shardech
==================================================================
Shard shard1rs at shard1rs/shard1-a:27017,shard1-b:27017,shard1-c:27017
{
  data: '1.73MiB',
  docs: 6666,
  chunks: 1,
  'estimated data per chunk': '1.73MiB',
  'estimated docs per chunk': 6666
}
---
Shard shard3rs at shard3rs/shard3-a:27017,shard3-b:27017,shard3-c:27017
{
  data: '1.7MiB',
  docs: 6552,
  chunks: 1,
  'estimated data per chunk': '1.7MiB',
  'estimated docs per chunk': 6552
}
---
Shard shard2rs at shard2rs/shard2-a:27017,shard2-b:27017,shard2-c:27017
{
  data: '1.75MiB',
  docs: 6723,
  chunks: 1,
  'estimated data per chunk': '1.75MiB',
  'estimated docs per chunk': 6723
}
---
Totals
{
  data: '5.19MiB',
  docs: 19941,
  chunks: 3,
  'Shard shard1rs': [
    '33.45 % data',
    '33.42 % docs in cluster',
    '273B avg obj size on shard'
  ],
  'Shard shard3rs': [
    '32.82 % data',
    '32.85 % docs in cluster',
    '272B avg obj size on shard'
  ],
  'Shard shard2rs': [
    '33.72 % data',
    '33.71 % docs in cluster',
    '273B avg obj size on shard'
  ]
}
```

**Interpretace:**

- **Databáze `pid`** má primární shard **shard2rs** (pevně nastavený v `init-cluster.js`, viz [Sharding](#sharding-minimálně-3)),
  na něm leží neshardovaná kolekce `routes`.
- **`pid.stops`** (`_id` hashovaný) – MongoDB při shardování prázdné kolekce rozdělil prostor hashů na 3 stejně
  velké rozsahy (hranice ±3 074 457 345 618 258 602, tj. třetiny rozsahu 64bitového hashe) a každý přidělil jinému
  shardu. Díky rovnoměrnému hashi je rozložení téměř dokonalé: **33,4 / 33,7 / 32,9 %** dokumentů i dat.
- **`pid.trips`** (`route_id` hashovaný + `_id`) – začínal stejnými třetinami, ale linky mají velmi rozdílný počet
  spojů, takže po importu měl jeden shard víc dat. Balancer provedl **2 úspěšné migrace** (`Migration Results for
  the last 24 hours: 2 Success`) a posunul hranici mezi shard3rs a shard1rs doprostřed jedné linky
  (`route_id: -2213258498804773463, _id: '618_400_260901'`) – právě to umožňuje `_id` ve složeném shard key.
  Výsledek: **33,2 / 34,8 / 32,0 %** dokumentů a 35,5 / 33,7 / 30,8 % dat (114,8 / 109,1 / 99,6 MiB).
- **Počet chunků je 1 na každém shardu**, přestože chunk má až 115 MiB a nastavená velikost je 8 MB. Od MongoDB 7.0
  balancer nevyrovnává počet chunků, ale **objem dat** – migruje, dokud rozdíl mezi shardy nepřekročí 3 × velikost
  chunku (24 MB). Automerger pak sousední chunky na stejném shardu sloučí (`last modified` s hodnotou `t: 3` ukazuje
  chunky změněné migrací a sloučením). Rozdíl 114,8 − 99,6 = 15,2 MiB je pod prahem, data jsou tedy vyvážená.
- **Osiřelé dokumenty** (`numOrphanedDocs`) jsou už **0** – dočasné kopie po migraci chunku (ve výpisu `check.sh`
  hned po importu 4 042 na shard1rs) byly po uplynutí `orphanCleanupDelaySecs` (15 min) smazány.

Distribuci dále rozebírá [dotaz 13](#dotaz-13) (`$shardedDataDistribution`) a směrování dotazů
[dotaz 14](#dotaz-14) (`explain`).

#### Zabezpečení

- **Interní autentizace uzlů – keyfile:** všechny `mongod` a `mongos` se navzájem ověřují sdíleným klíčem
  (`--keyFile /key/keyfile`). Klíč **není v repozitáři**: vygeneruje ho při prvním startu služba `mongo-keyfile`
  (`scripts/gen-keyfile.sh`, 756 náhodných bajtů z `/dev/urandom` zakódovaných base64) do pojmenovaného volume
  `mongo-keyfile`, nastaví vlastníka UID 999 (uživatel `mongodb` v obrazu) a práva 400. Existující klíč se
  nepřepisuje, aby se uzly s daty po restartu znovu ověřily. Zapnutý keyfile zároveň zapíná řízení přístupu.
- **Autentizace klientů:** SCRAM-SHA-256, přihlašovací údaje se čtou ze souboru `.env` (nejsou v
  `docker-compose.yml` ani ve skriptech).
- **Výjimka localhost:** dokud v databázi neexistuje uživatel, smí první uživatele vytvořit a sadu inicializovat
  jen spojení z `localhost`. Spojení z jiného kontejneru je vzdálené, proto inicializační služby běží
  v síťovém prostoru inicializovaného uzlu (`network_mode: "service:shard1-a"` apod.). Výjimka platí pro každý
  shard zvlášť, proto má každý shard lokálního správce (stejné jméno a heslo jako správce clusteru) – je potřeba
  pro údržbu přímo na shardu (`rs.status()` v `check.sh` a `rs-stav.sh`).
- **Autorizace (role):**

| Uživatel (proměnná v `.env`) | Role | Použití |
|---|---|---|
| `MONGO_ROOT_USER` (admin) | `root` | inicializace, správa clusteru, dotazy 12 a 13 |
| `MONGO_APP_USER` (pid_app) | `readWrite` na `pid` | import dat, zápisy v dotazu 15 a měření PACELC |
| `MONGO_READER_USER` (pid_reader) | `read` na `pid` | Compass Web, analytické dotazy 1–11 a 14 |

- **Validace schématu:** každá kolekce má validátor `$jsonSchema` (`scripts/schemas.js`) s povinnými poli,
  datovými typy, rozsahy (např. souřadnice, časy 0–172 800 s), výčty (`route_type`, `location_type`,
  `pickup_type`) a regulárními výrazy (`route_id` ve tvaru `L` + číslo, časy `HH:MM:SS`, barva). Nastavení
  `validationLevel: "strict"` (kontroluje se každý vkládaný i měněný dokument) a `validationAction: "error"`
  (nevyhovující dokument je odmítnut). Při opakovaném startu init skript schéma aktualizuje příkazem `collMod`.
- **Síť:** porty jsou zveřejněné jen na `127.0.0.1` (`mongos` a Compass Web), datové uzly a config servery
  jsou dostupné jen uvnitř sítě Docker.

Funkčnost autorizace a validace dokládá `scripts/autorizace.sh`
(`docker compose exec mongos sh /scripts/autorizace.sh`, dlouhé chybové hlášky zkráceny):

```
=== pid_reader (role read) ===
čtení: počet linek                                      871
zápis: insertOne do routes                              MongoServerError: not authorized on pid to execute command { insert: "routes", ... }
=== pid_app (role readWrite) ===
zápis: insert + delete v pomocné kolekci                true
zápis neplatného dokumentu (validace)                   MongoServerError: Document failed validation
čtení uživatelů v databázi admin                        MongoServerError: not authorized on admin to execute command { aggregate: "system.users", ... }
správa clusteru: sh.stopBalancer()                      MongoServerError: not authorized on admin to execute command { balancerStop: 1, ... }
=== bez přihlášení ===
čtení: počet linek                                      MongoServerError: Command aggregate requires authentication
```

Analytik smí jen číst, aplikační uživatel smí zapisovat jen do databáze `pid` a nesmí spravovat cluster ani číst
uživatele, nepřihlášený klient nesmí nic. Dokument bez povinných polí (`route_type`, `mode` …) databáze odmítne
i oprávněnému uživateli.

## Popis docker-compose.yml

### Služby

| Služba | Obraz | Účel |
|---|---|---|
| `mongo-keyfile` | `mongo:${MONGO_VERSION}` | jednorázově vygeneruje keyfile (`scripts/gen-keyfile.sh`), běží bez sítě (`network_mode: none`) |
| `cfg1`, `cfg2`, `cfg3` | `mongo:${MONGO_VERSION}` | `mongod --configsvr --replSet cfgrs` – config servery |
| `shard1-a` … `shard3-c` (9 služeb) | `mongo:${MONGO_VERSION}` | `mongod --shardsvr --replSet shardNrs` – datové uzly |
| `cfg-init` | `mongo:${MONGO_VERSION}` | inicializace sady `cfgrs` (`scripts/init-replset.js`) |
| `shard1-init`, `shard2-init`, `shard3-init` | `mongo:${MONGO_VERSION}` | inicializace sad shardů a lokálního správce (`scripts/init-replset.js`) |
| `mongos` | `mongo:${MONGO_VERSION}` | `mongos --configdb cfgrs/cfg1,cfg2,cfg3` – směrovač; spouštějí se v něm i kontrolní skripty a dotazy |
| `cluster-init` | `mongo:${MONGO_VERSION}` | správce clusteru, write concern, shardy, uživatelé, kolekce s validací, sharding, chunky, indexy (`scripts/init-cluster.js`) |
| `data-import` | `mongo:${MONGO_VERSION}` | import dat přes `mongoimport` (`scripts/import-data.sh`) |
| `compass-web` | `haohanyang/compass-web:${COMPASS_WEB_VERSION}` | webové rozhraní, připojení jako `pid_reader` |

Opakující se nastavení uzlů je zapsáno jednou pomocí YAML kotev (`x-shard-node`, `x-config-node`,
`x-healthcheck`, `x-replset-init`) a do služeb vloženo přes `<<: *kotva`. Všechny uzly naslouchají na portu
27017 (`--port 27017` – bez něj by config server používal 27019 a shard 27018) a na všech rozhraních kontejneru
(`--bind_ip_all`), protože se k nim připojují ostatní kontejnery.

### Porty

| Port na hostiteli | Služba | Účel |
|---|---|---|
| `127.0.0.1:${MONGOS_PORT}` (výchozí 27017) → 27017 | `mongos` | připojení klientů (mongosh, Compass) |
| `127.0.0.1:${COMPASS_PORT}` (výchozí 18080) → 8080 | `compass-web` | webové rozhraní |

Ostatní služby nemají zveřejněný žádný port, jsou dostupné jen uvnitř sítě Docker na portu 27017.
Porty jsou nastavitelné v `.env`. Compass Web má výchozí port 18080, protože běžný port 8080 používá mnoho
jiných aplikací (na autorově počítači byl obsazený). Na Windows může být port obsazený jiným programem
(`netstat -ano | findstr :18080`) nebo vyhrazený Hyper-V (`netsh interface ipv4 show excludedportrange protocol=tcp`).

### Volumes

| Volume / připojení | Cíl | Obsah, co přežije restart |
|---|---|---|
| `mongo-keyfile` (pojmenovaný) | `/key` | keyfile; ve všech uzlech připojen jen pro čtení (`:ro`) |
| `cfg1-data` … `cfg3-data` | `/data/configdb` | data config serverů (metadata, chunky, uživatelé) |
| `shard1-a-data` … `shard3-c-data` (9×) | `/data/db` | data, indexy, žurnál a oplog datových uzlů |
| `${SCRIPTS_DIR}` (`./scripts`, bind mount, `:ro`) | `/scripts` | init skripty, schémata, kontrolní a pomocné skripty |
| `${DATA_DIR}` (`./data`, bind mount, `:ro`) | `/import` | importované soubory `*.jsonl.gz` (jen `data-import`) |
| `./queries.txt` (bind mount, `:ro`) | `/queries/queries.txt` | dotazy pro `run-queries.sh` (jen `mongos`) |

Pojmenované volumes přežijí `docker compose down` i restart kontejnerů; smaže je až `docker compose down -v`.

### Proměnné prostředí

Všechny hodnoty se načítají ze souboru `.env` (vzor `.env.example`):

| Proměnná | Význam |
|---|---|
| `MONGO_VERSION`, `COMPASS_WEB_VERSION` | verze obrazů (bez `latest`) |
| `MONGO_ROOT_USER`, `MONGO_ROOT_PASSWORD` | správce clusteru a lokální správce shardů |
| `MONGO_APP_USER`, `MONGO_APP_PASSWORD` | aplikační uživatel (`readWrite` na `pid`) |
| `MONGO_READER_USER`, `MONGO_READER_PASSWORD` | analytik (`read` na `pid`) |
| `MONGOS_PORT`, `COMPASS_PORT` | porty na hostiteli |
| `DATA_DIR`, `SCRIPTS_DIR` | cesty ke složkám s daty a skripty |
| `MONGO_CACHE_GB` | velikost mezipaměti WiredTiger každého `mongod` |
| `SHARD_MEM_LIMIT`, `CONFIG_MEM_LIMIT`, `MONGOS_MEM_LIMIT`, `COMPASS_MEM_LIMIT` | limity paměti kontejnerů |

Do kontejnerů se předávají jako proměnné prostředí: inicializační služby dostávají `RS_NAME`, `RS_MEMBERS`,
`RS_CONFIGSVR` (definice sady) a přihlašovací údaje, `mongos` přihlašovací údaje všech tří uživatelů pro
kontrolní a pomocné skripty, `compass-web` připojovací řetězec `CW_MONGO_URI` s uživatelem `pid_reader`.
Hesla nesmí obsahovat znaky `@ : /`, protože se vkládají do URI.

### Sítě

Všechny služby jsou v uživatelské síti `mongo-cluster` (název v Dockeru `pid-mongo-cluster`) a navzájem se
adresují **názvem služby** (`shard1-a:27017`, `cfg1:27017`, `mongos:27017`) přes vestavěný DNS Dockeru;
stejné názvy jsou uložené v konfiguraci replikačních sad. Inicializační služby `cfg-init`, `shardN-init` a
`cluster-init` nemají vlastní síťové rozhraní – sdílejí síťový prostor uzlu, který inicializují
(`network_mode: "service:…"`), aby jejich spojení na `127.0.0.1` bylo pro `mongod` lokální.
`mongo-keyfile` síť nepotřebuje (`network_mode: none`).

### Závislosti, pořadí startu a healthchecky

```
mongo-keyfile (completed) ─▶ cfg1-3, shard1-a … shard3-c (healthy)
cfg1-3 (healthy) ─▶ cfg-init (completed) ─▶ mongos (healthy) ─┐
shardN-a/b/c (healthy) ─▶ shardN-init (completed) ────────────┴▶ cluster-init (completed)
cluster-init (completed) ─▶ data-import (completed) ─▶ compass-web
```

- Healthcheck všech `mongod` i `mongos`: `mongosh --quiet --eval "db.adminCommand('ping').ok"` (`ping`
  nevyžaduje přihlášení), `interval: 10s`, `timeout: 5s`, `retries: 30`, `start_period: 30s`,
  `start_interval: 2s` (v době startu se kontroluje každé 2 s, takže závislé služby startují bez zbytečného čekání).
- Datové uzly a config servery čekají na `mongo-keyfile` (`service_completed_successfully`), protože bez klíče
  by se nespustily. Inicializace sady čeká, až jsou zdraví **všichni** její členové (`rs.initiate` musí všechny
  kontaktovat). `mongos` čeká na inicializovanou sadu config serverů. `cluster-init` čeká na zdravý mongos a na
  všechny tři inicializované shardy, `data-import` na dokončený `cluster-init`, `compass-web` na dokončený import.
- Žádná služba nepoužívá pevné čekání `sleep`. Uvnitř skriptů se čeká jen na splnění podmínky (např. zvolení
  primárního uzlu) s opakovaným dotazem na stav a časovým limitem 180 s.
- Databázové služby mají `restart: unless-stopped`, jednorázové `restart: "no"`.

### Inicializační skripty

| Pořadí | Skript (služba) | Co dělá | Idempotence |
|---|---|---|---|
| 1 | `gen-keyfile.sh` (`mongo-keyfile`) | vygeneruje keyfile, nastaví vlastníka a práva | existující neprázdný klíč ponechá |
| 2 | `init-replset.js` (`cfg-init`, `shardN-init`) | `rs.initiate` (u config serverů s `configsvr: true`, priorita prvního člena 2), čeká na primární uzel, u shardů vytvoří lokálního správce | sadu inicializuje jen bez `hello().setName`; uživatele vytváří jen, pokud se pod ním nelze přihlásit |
| 3 | `init-cluster.js` (`cluster-init`) | správce clusteru, `setDefaultRWConcern`, `sh.addShard` ×3, uživatelé `pid_app` a `pid_reader`, kolekce s `$jsonSchema`, `sh.shardCollection`, `configureCollectionBalancing`, indexy | správce jen bez možnosti přihlášení, shard jen pokud chybí v `listShards`, uživatele aktualizuje `updateUser`, kolekci jen pokud neexistuje (jinak `collMod`), sharding jen u neshardované kolekce, `createIndex` a nastavení chunku jsou idempotentní |
| 4 | `import-data.sh` (`data-import`) | `mongoimport` tří souborů přes mongos jako `pid_app`, kontrola počtu dokumentů po importu | porovná počet dokumentů v kolekci s počtem řádků souboru: shoda → přeskočí, prázdná → importuje, jiný počet (přerušený import) → vyprázdní a importuje znovu |

Režim `mongoimport --mode upsert` použít nešlo: u shardované kolekce musí filtr upsertu obsahovat celý shard key,
`mongoimport` však hledá jen podle `_id`. Opakované `docker compose up -d` bylo ověřeno – všechny jednorázové
služby skončí s kódem 0 a počty dokumentů se nezmění.

Pomocné skripty spouštěné ručně (`docker compose exec mongos sh /scripts/…`): `check.sh` (kontrola clusteru),
`run-queries.sh` (dotazy z `queries.txt`), `rs-stav.sh` a `failover-dotaz.sh` (dotaz 15), `pacelc.sh` (měření
latence), `autorizace.sh` (ukázka oprávnění), `distribuce.sh` (výstupy `sh.status()` a `getShardDistribution()`).

### Omezení prostředků

| Služby | Limit paměti (`mem_limit`) | Další nastavení |
|---|---|---|
| 9 datových uzlů | `${SHARD_MEM_LIMIT}` = 640 MB | mezipaměť WiredTiger 0,25 GB (`MONGO_CACHE_GB`) |
| 3 config servery | `${CONFIG_MEM_LIMIT}` = 448 MB | mezipaměť WiredTiger 0,25 GB |
| `mongos` | `${MONGOS_MEM_LIMIT}` = 384 MB | – |
| `compass-web` | `${COMPASS_MEM_LIMIT}` = 384 MB | – |

Součet limitů je asi 7,9 GB, skutečná spotřeba je nižší. Bez nastavení by si každý `mongod` vzal pro mezipaměť
50 % paměti dostupné kontejneru a 12 procesů by si konkurovalo. MongoDB neběží v JVM, velikost haldy se tedy
nenastavuje – její obdobou je velikost mezipaměti WiredTiger. Na Windows s Docker Desktop (WSL2) má Docker
k dispozici ve výchozím stavu polovinu RAM, tj. 8 GB na počítači s 16 GB.

## Případ užití

Řešení slouží jako **analytická databáze jízdních řádů pro plánování a hodnocení veřejné dopravy**: kolik spojů
jede v jednotlivých dnech, kde jsou nejvytíženější uzly, jak často jezdí linky, jaká je cestovní rychlost, kde
chybí bezbariérovost, které linky obsluhují dané místo. Uživatelem je analytik dopravní organizace (role
`pid_reader`), data nahrává importní proces (role `pid_app`).

**Proč MongoDB:**

- Spoj s posloupností zastavení je přirozeně **dokument s vnořeným polem** – zastavení se čtou vždy se spojem,
  takže vnoření odpovídá přístupu k datům a odstraní spojování 1,77 mil. řádků `stop_times` s 86 tisíci spojů.
- **Agregační pipeline** pokrývá celý analytický řetězec: `$unwind` vnořených polí, `$group`, `$lookup` mezi
  kolekcemi, okenní funkce `$setWindowFields`, `$facet`, `$unionWith`.
- **Geoprostorové indexy** `2dsphere` a `$geoNear` pro dotazy „co je v okolí“ (dotazy 6 a 7).
- **Validace `$jsonSchema`** dává pružnému dokumentovému modelu pevná pravidla.
- Shardování s hashovaným klíčem rozloží data i bez ručního dělení.

**Proč ne jiná NoSQL databáze:**

- **Redis** drží data primárně v RAM a hodí se na rychlý přístup podle klíče (např. odjezdy ze zastávky v reálném
  čase). Analytické spojování tří datových sad by vyžadovalo ruční denormalizaci a Redis Query Engine neumí
  ekvivalent `$lookup`; v clusteru navíc víceklíčové operace vyžadují umístění klíčů do stejného slotu.
- **Apache Cassandra** je navržená pro vysoký objem zápisů a dotazy podle partition key. Nepodporuje spojování
  tabulek ani obecné agregace, takže každý z dotazů by vyžadoval vlastní tabulku navrženou pro konkrétní dotaz.
  Pro statická data s mnoha různými analytickými otázkami je to nevhodné.
- **Neo4j** (grafová DB) by se hodil na hledání spojení mezi zastávkami (graf sítě), ale není mezi databázemi
  povolenými pro 1. část a pro agregační analýzy jízdních řádů nemá výhodu.

## Výhody a nevýhody

**Výhody:**

- Dokumentový model s vnořenými zastaveními odpovídá struktuře dat – jeden dokument = jeden spoj se vším,
  co k němu patří; dotazy nad spojem nepotřebují spojování.
- Bohatý agregační jazyk umožnil všechny analytické otázky vyřešit přímo v databázi bez aplikační vrstvy.
- Hashovaný složený shard key dává rovnoměrné rozložení a zároveň cílené dotazy podle linky (dotaz 14: 3 ms
  proti 140 ms).
- Replikační sady se zotaví z výpadku uzlu automaticky během sekund a bez ztráty potvrzených zápisů (dotaz 15).
- Celé nasazení je reprodukovatelné a idempotentní jedním příkazem.

**Nevýhody:**

- **Náročnost:** 13 procesů a 21 služeb pro 330 MB dat; na jednom počítači je shardování spíše demonstrací
  než přínosem výkonu – dotaz 4 (6 s) by na jednom uzlu s dostatkem paměti běžel podobně rychle.
- **Dotazy bez shard key** jdou na všechny shardy (scatter-gather) – např. hledání spojů přes zastávku nebo
  geografické dotazy.
- **Denormalizace:** vnořená zastavení zvětšují dokumenty (průměrně 3,9 kB) a analýzy přes všechna zastavení
  musejí pole rozbalit (`$unwind` přes milion prvků).
- **Kalendář rozpadlý na data** (`service_dates`) je pohodlný pro dotazy, ale při změně jízdního řádu se musí
  přepočítat celé pole.
- `$lookup` do neshardované kolekce `routes` zatěžuje primární shard (shard2rs).
- Licence SSPL MongoDB Community Serveru není licencí schválenou OSI (omezuje poskytování DB jako služby).

## CAP teorém a PACELC

### Nastavení, ze kterého garance vyplývají

| Nastavení | Hodnota | Kde |
|---|---|---|
| výchozí write concern | `{ w: "majority", j: true }` | `setDefaultRWConcern` v `init-cluster.js` |
| výchozí read concern | `local` | `setDefaultRWConcern` |
| read preference | `primary` (výchozí ovladače) | – |
| členů v sadě / většina | 3 / 2 | `rs.initiate` |

### CAP

Při rozdělení sítě (P) volí nasazení **konzistenci (CP)**. Zápis vždy jde na primární uzel a primárním uzlem
může být jen ten, kdo vidí většinu sady. Pokud se primární uzel ocitne v menšinové části sítě, sám odstoupí
(SECONDARY) a zápisy v jeho části selžou; v části s většinou se zvolí nový primární uzel. Systém tedy dočasně
obětuje dostupnost části klientů, aby nevznikly dvě nezávislé verze dat. Zápisy potvrzené většinou přežijí
každé převzetí role (zvolen může být jen uzel s nejaktuálnějším oplogem).

Pro případ užití je to dostačující: jízdní řád je referenční údaj, nesmí se rozcházet mezi uzly, a krátká
nedostupnost zápisů (sekundy během volby) nevadí, protože se data nahrávají jen při importu.

**Kdy může klient přečíst neaktuální data:** s `readConcern: "local"` vrací primární uzel i data, která ještě
nepotvrdila většina. Pokud primární uzel po takovém zápisu vypadne dřív, než se zápis replikuje, nový primární
uzel ho mít nebude a starý ho po návratu vrátí zpět (rollback) – klient tak mohl přečíst hodnotu, která „zmizí“.
Druhý případ nastane s `readPreference: secondary`, kdy sekundární uzel může být o zpoždění replikace pozadu.
Silnější garanci dává `readConcern: "majority"` (jen data potvrzená většinou) nebo `"linearizable"`.

Simulace výpadku v [dotazu 15](#dotaz-15) ukazuje chování při výpadku primárního uzlu: nový primární uzel
(shard2-b) byl zvolen automaticky (term 1 → 2), čtení i zápisy s `w: majority` pokračovaly (zbylí 2 členové
tvoří většinu) a po návratu shard2-a díky prioritě 2 převzal roli zpět (term 3). Žádný potvrzený zápis se neztratil.

### PACELC

Nasazení spadá do kategorie **PC/EC**:

- **PC** – při rozdělení sítě (Partition) volí konzistenci (viz CAP výše).
- **EC** – i bez rozdělení sítě (Else) volí konzistenci před latencí: každý zápis čeká na potvrzení
  sekundárním uzlem (`w: "majority"`) a čte se z primárního uzlu.

Jak nastavení posouvá řešení mezi latencí a konzistencí:

- `w: 1` – potvrzení jen primárním uzlem: nižší latence, ale zápis se může při výpadku ztratit (→ EL).
- `w: "majority"` – potvrzení většinou: vyšší latence, zápis přežije výpadek primárního uzlu (→ EC).
- `readPreference: secondary` / `nearest` – nižší latence a rozložení zátěže čtení, ale možné neaktuální data.
- `readConcern: "majority"` / `"linearizable"` – silnější konzistence čtení za cenu latence.

**Měření** (`docker compose exec mongos sh /scripts/pacelc.sh`): 300 zápisů do pomocné kolekce (leží na shard2rs)
pro každé nastavení, střídavě dvakrát, aby se potlačil vliv zahřívání:

```
{
  writeConcern: '{"w":1}',
  zapisu: 300,
  median_ms: 1.53,
  p95_ms: 2.08,
  max_ms: 2.88
}
{
  writeConcern: '{"w":"majority"}',
  zapisu: 300,
  median_ms: 2.72,
  p95_ms: 3.38,
  max_ms: 4.03
}
{
  writeConcern: '{"w":1}',
  zapisu: 300,
  median_ms: 1.23,
  p95_ms: 1.86,
  max_ms: 4.89
}
{
  writeConcern: '{"w":"majority"}',
  zapisu: 300,
  median_ms: 2.52,
  p95_ms: 3,
  max_ms: 6.87
}
```

| writeConcern | medián | 95. percentil |
|---|---|---|
| `w: 1` | 1,23–1,53 ms | 1,86–2,08 ms |
| `w: "majority"` | 2,52–2,72 ms | 3,00–3,38 ms |

Potvrzení většinou trvá zhruba **dvojnásobek** – primární uzel musí počkat, až zápis převezme a potvrdí aspoň
jeden sekundární uzel, tj. jedna síťová výměna navíc. Absolutní rozdíl (asi 1,3 ms) je malý, protože všechny uzly
běží na jednom počítači a síť mezi kontejnery má zpoždění v řádu desetin milisekundy. V nasazení s členy sad
v různých datových centrech by se ke každému zápisu `majority` přičetla doba odezvy sítě mezi centry (jednotky
až desítky ms) a kompromis by byl výrazně citelnější.

## Další specifika

Řešení se od doporučeného produkčního nasazení liší v těchto bodech:

1. **Všechny uzly na jednom hostiteli** a jeden `mongos` – produkčně by členové sad byli na různých strojích
   (ideálně v různých datových centrech) a mongos by běžel u každého aplikačního serveru. Cílem je předvést
   mechanismy shardingu a replikace na běžném počítači.
2. **Inicializace přes sdílený síťový prostor** (`network_mode: "service:…"`) – umožňuje použít výjimku
   localhost bez ručního `docker exec`, a tedy plně automatický start.
3. **Priorita 2 prvního člena sady** – v doporučeném nasazení mají členové stejnou prioritu; zde zajišťuje,
   že inicializační skript běží na budoucím primárním uzlu a že se po výpadku obnoví výchozí rozložení rolí.
4. **Zmenšená mezipaměť WiredTiger** (0,25 GB, minimum) a limity paměti – kvůli 13 procesům na 16 GB RAM.
5. **Zmenšená velikost chunku** (8 MB a 1 MB místo 128 MB) – aby balancer vyrovnával data při malém objemu.
6. **Neshardovaná kolekce `routes`** na primárním shardu – vědomá volba pro malý číselník.
7. **Bez TLS**, porty jen na `127.0.0.1` – viz Úvod.
8. **Předzpracování dat mimo databázi** (`data/priprava_dat.py`): vnoření `stop_times` do spojů, rozpad
   kalendáře na data, pomocné pole `zones` – data v repozitáři jsou již ve tvaru pro `mongoimport`.

## Dataset

### Zdroj a licence

- **Zdroj:** Otevřená data PID – jízdní řády ve formátu GTFS, soubor `PID_GTFS.zip`
  z adresy https://data.pid.cz/PID_GTFS.zip, staženo **17. 11. 2026**; období platnosti 17.–30. 11. 2026
  (`feed_info.txt`, vydavatel ROPID).
- **Licence:** CC BY 4.0, autor ROPID (Regionální organizátor Pražské integrované dopravy). Data jsou upravena
  skriptem `data/priprava_dat.py` (viz níže).
- **Verze dat:** PID zveřejňuje jen aktuální soubor (denně přegenerovaný, bez archivu s pevnou adresou), proto je
  původní soubor uložen v repozitáři (`data/PID_GTFS.zip`, 44 MB) s otiskem SHA-256
  `52f7aed3adb12dcd3e8fcb586e0f25dbdf02dd2ebc3ac493ade05229bae81e41`; otisky všech souborů jsou v `data/SHA256SUMS`.

### Datové soubory a jejich struktura

Skript `data/priprava_dat.py` (Python, pandas) převede GTFS na tři soubory JSON Lines komprimované gzipem;
výstup je deterministický (stejný vstup → bajtově stejné soubory):

| Soubor | Dokumentů | Velikost (gzip / rozbaleno) | Zdroj v GTFS |
|---|---|---|---|
| `routes.jsonl.gz` | 871 | < 0,1 MB | `routes.txt` + `route_sub_agencies.txt` |
| `stops.jsonl.gz` | 19 941 | 0,4 MB | `stops.txt` |
| `trips.jsonl.gz` | 85 952 (1 772 959 vnořených zastavení) | 24,4 MB / 338 MB | `trips.txt` + `stop_times.txt` + `calendar.txt` + `calendar_dates.txt` |

Ukázka dokumentu spoje (skutečný dokument, zkrácená pole `service_dates` a `stop_times`, spoj má 41 zastavení):

```json
{"_id": "22_12057_260831", "route_id": "L22", "service_id": "1111100-1",
 "service_dates": [{"$date": "2026-11-18T00:00:00Z"}, {"$date": "2026-11-19T00:00:00Z"}, ...],
 "headsign": "Nádraží Hostivař", "direction_id": 0, "shape_id": "L22V22", "wheelchair_accessible": 1,
 "bikes_allowed": 0, "exceptional": false, "sub_agency_id": 1,
 "stop_times": [
   {"seq": 1, "stop_id": "U872Z1P", "arr": "08:34:00", "dep": "08:34:00", "arr_s": 30840, "dep_s": 30840,
    "dist_km": 0.0, "pickup_type": 0, "drop_off_type": 0, "trip_operation_type": 1},
   {"seq": 2, "stop_id": "U636Z1P", "arr": "08:34:00", "dep": "08:34:00", "arr_s": 30840, "dep_s": 30840,
    "dist_km": 0.44, "pickup_type": 3, "drop_off_type": 3, "trip_operation_type": 1},
   ...]}
```

| Kolekce | Hlavní pole (typ) |
|---|---|
| `routes` | `_id` (string, `L` + číslo), `short_name`, `long_name` (string), `route_type` (int, kód GTFS), `mode` (string, český název druhu dopravy), `color` (hex), `is_night`, `is_regional`, `is_substitute_transport` (bool), `sub_agencies` (pole objektů: `sub_agency_id`, `name`, `licence_number`) |
| `stops` | `_id` (stop_id), `name`, `location` (GeoJSON Point [lon, lat]), `zone_id` (string), `zones` (pole pásem), `zone_region_type`, `location_type`, `wheelchair_boarding` (int), `parent_station`, `platform_code`, `asw` (objekt: `node_id`, `stop_id`) |
| `trips` | `_id` (trip_id), `route_id` → `routes._id`, `service_id`, `service_dates` (pole date), `headsign`, `direction_id`, `wheelchair_accessible`, `bikes_allowed` (int), `exceptional` (bool), `block_id`, `shape_id`, `sub_agency_id` → `routes.sub_agencies`, `stop_times` (pole objektů: `seq`, `stop_id` → `stops._id`, `arr`/`dep` (string HH:MM:SS), `arr_s`/`dep_s` (int, sekundy od půlnoci provozního dne), `dist_km` (double), `pickup_type`, `drop_off_type`, `trip_operation_type`) |

**Úpravy dat a jejich důvod** (vychází z analýzy v notebooku):

- `stop_times` jsou vnořené do spojů – zastavení nemají samostatný význam a čtou se se spojem.
- Časy jsou uložené jako text i jako sekundy: GTFS povoluje hodiny ≥ 24 (maximum v datech 43:14:30), takže
  čas nelze uložit jako `date`; sekundy umožňují výpočty (doba jízdy, intervaly).
- Kalendář (týdenní vzor + výjimky) je rozpadlý na pole konkrétních dat `service_dates` v období platnosti.
- `zone_id` s více pásmy („P,0“) je rozdělen do pole `zones`; hodnota „-“ (mimo tarif) se do pole nepřebírá.
- Prázdné hodnoty se nevkládají (pole chybí), logické hodnoty 0/1 jsou převedené na `bool`, číselné kódy na `int`.

**Proč jiné datové struktury nebyly zvoleny:** samostatná kolekce `stop_times` (normalizace jako v GTFS) by
vyžadovala `$lookup` 1,77 mil. dokumentů pro téměř každý dotaz; vnoření celých spojů do linek by vytvořilo
dokumenty přes limit 16 MB (linka L22 má 1 276 spojů) a znemožnilo rozložení linky na více chunků; samostatná
kolekce kalendáře by vyžadovala další `$lookup` při každém filtrování podle dne.

### Hlavní zjištění z analýzy dat

Notebook [`data/analyza_dat.ipynb`](data/analyza_dat.ipynb) (knihovny v `data/requirements.txt`) obsahuje pro každý
soubor počty záznamů a sloupců, datové typy, chybějící hodnoty, statistiky, četnosti, grafy a kontrolu vazeb:

- **Propojitelnost:** 100 % spojů odkazuje na existující linku, 100 % zastavení na existující zastávku a 100 %
  spojů na existujícího dopravce; všech 871 linek má aspoň jeden spoj. 94,5 % nástupišť obsluhuje aspoň jeden spoj.
- 545 spojů (24 linek) nemá v období platnosti žádný den provozu; 1 472 spojů přejíždí půlnoc (čas ≥ 24:00);
  1 558 spojů je označeno jako výjimečné. Nejdelší spoj (linka 425) měří 170 km.
- 1 046 zastávek nemá číslo ASW – technické body (uzly, nástupní plochy, železniční body); dotazy je filtrují.
- `wheelchair_boarding` je u 65 % zastávek 0 = „bez informace“, což ovlivňuje výklad dotazu 9.
- `block_id` chybí u 92 % spojů, `long_name` u 8 linek, `name` u 629 obecných uzlů – pole proto nejsou
  ve schématu povinná.
- Souřadnice leží v rozsahu 12,86–15,91° v. d. a 49,01–50,96° s. š.; schéma povoluje 11,5–19,5° a 48–51,5°.

## Dotazy

Všech 15 dotazů je v souboru [`queries.txt`](queries.txt) se shodným číslováním a zadáním. Dotazy 1–14 spustí
skript `run-queries.sh` uvnitř kontejneru `mongos` pod uživatelem uvedeným u dotazu
(`docker compose exec mongos sh /scripts/run-queries.sh [čísla]`); dotaz 15 je postup s příkazy Dockeru.
Referenční pracovní den je středa 18. 11. 2026. Řada postupuje od přehledu sítě (1–3) přes vytíženost
a provoz (4–5), geografii (6–7), kvalitu služby (8–11) až k práci s clusterem (12–15).

### Dotaz 1

**Zadání:** Jak je složená síť PID? Počet linek podle druhu dopravy včetně nočních, regionálních a náhradních linek a celkový počet linek v jednom průchodu daty.

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 1`

```javascript
db.routes.aggregate([
  { $facet: {
      podle_druhu: [
        { $group: {
            _id: "$mode",
            linek: { $sum: 1 },
            nocnich: { $sum: { $cond: ["$is_night", 1, 0] } },
            regionalnich: { $sum: { $cond: ["$is_regional", 1, 0] } },
            nahradnich: { $sum: { $cond: ["$is_substitute_transport", 1, 0] } }
        } },
        { $sort: { linek: -1 } }
      ],
      celkem: [ { $count: "linek" } ]
  } }
])
```

**Výstup:**

```
[
  {
    podle_druhu: [
      {
        _id: 'autobus',
        linek: 734,
        nocnich: 34,
        regionalnich: 507,
        nahradnich: 27
      },
      {
        _id: 'vlak',
        linek: 86,
        nocnich: 0,
        regionalnich: 86,
        nahradnich: 0
      },
      {
        _id: 'tramvaj',
        linek: 38,
        nocnich: 10,
        regionalnich: 0,
        nahradnich: 1
      },
      {
        _id: 'trolejbus',
        linek: 7,
        nocnich: 0,
        regionalnich: 0,
        nahradnich: 0
      },
      {
        _id: 'metro',
        linek: 3,
        nocnich: 0,
        regionalnich: 0,
        nahradnich: 0
      },
      {
        _id: 'přívoz',
        linek: 2,
        nocnich: 0,
        regionalnich: 0,
        nahradnich: 0
      },
      {
        _id: 'lanovka',
        linek: 1,
        nocnich: 0,
        regionalnich: 0,
        nahradnich: 0
      }
    ],
    celkem: [ { linek: 871 } ]
  }
]
```

**Vysvětlení:** `$facet` spustí nad stejnými vstupními dokumenty dvě nezávislé dílčí pipeline v jednom průchodu kolekcí `routes`.
Větev `podle_druhu` seskupí linky podle pole `mode` (`$group`) a pomocí `$sum` s `$cond` spočítá, kolik linek
v každé skupině má příznak `is_night`, `is_regional` a `is_substitute_transport` (logické hodnoty převedené při
přípravě dat z GTFS „0/1“ na `bool`). `$sort` seřadí skupiny sestupně. Větev `celkem` jen spočítá dokumenty (`$count`).
Kolekce `routes` není shardovaná, takže dotaz zpracuje jen primární shard databáze (shard2rs).

**Interpretace:** Síť PID tvoří 871 linek. Naprosto převažují autobusy (734), z nichž 507 je regionálních – PID tedy není jen
městská doprava, ale integrovaný systém Prahy a Středočeského kraje. Vlaky (86) jsou všechny regionální.
Noční provoz zajišťuje 34 autobusových a 10 tramvajových linek. 28 náhradních linek odráží výluky platné
v období dat. Tento přehled určuje kontext pro další dotazy (které druhy dopravy porovnávat).

### Dotaz 2

**Zadání:** Kteří dopravci zajišťují v pracovní den nejvíc spojů? Pro každého dopravce počet spojů, počet různých linek a ujeté kilometry (součet délek spojů), 10 největších.

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 2`

```javascript
db.trips.aggregate([
  { $match: { service_dates: ISODate("2026-11-18T00:00:00Z") } },
  { $group: {
      _id: "$sub_agency_id",
      spoju: { $sum: 1 },
      linky: { $addToSet: "$route_id" },
      km: { $sum: { $last: "$stop_times.dist_km" } }
  } },
  { $lookup: {
      from: "routes",
      let: { sid: "$_id" },
      pipeline: [
        { $unwind: "$sub_agencies" },
        { $match: { $expr: { $eq: ["$sub_agencies.sub_agency_id", "$$sid"] } } },
        { $limit: 1 },
        { $project: { _id: 0, nazev: "$sub_agencies.name" } }
      ],
      as: "dopravce"
  } },
  { $project: {
      _id: 0,
      sub_agency_id: "$_id",
      dopravce: { $first: "$dopravce.nazev" },
      spoju: 1,
      linek: { $size: "$linky" },
      vozokm: { $round: ["$km", 0] }
  } },
  { $sort: { spoju: -1 } },
  { $limit: 10 }
])
```

**Výstup:**

```
[
  {
    spoju: 28509,
    sub_agency_id: 1,
    dopravce: 'Dopravní podnik hl. m. Prahy, akciová společnost',
    linek: 205,
    vozokm: 335067
  },
  {
    spoju: 3768,
    sub_agency_id: 8,
    dopravce: 'ARRIVA CITY a.s.',
    linek: 74,
    vozokm: 69205
  },
  {
    spoju: 2921,
    sub_agency_id: 10,
    dopravce: 'ČSAD Střední Čechy , a.s.',
    linek: 69,
    vozokm: 54211
  },
  {
    spoju: 2740,
    sub_agency_id: 31,
    dopravce: 'České dráhy, a.s.',
    linek: 77,
    vozokm: 92768
  },
  {
    spoju: 2663,
    sub_agency_id: 21,
    dopravce: 'ARRIVA STŘEDNÍ ČECHY s.r.o.',
    linek: 92,
    vozokm: 57423
  },
  {
    spoju: 1972,
    sub_agency_id: 12,
    dopravce: 'ČSAD Benešov s.r.o.',
    linek: 71,
    vozokm: 42881
  },
  {
    spoju: 1490,
    sub_agency_id: 13,
    dopravce: 'Okresní autobusová doprava Kolín, s.r.o.',
    linek: 52,
    vozokm: 32855
  },
  {
    spoju: 1101,
    sub_agency_id: 11,
    dopravce: 'ČSAD POLKOST, spol. s r.o.',
    linek: 36,
    vozokm: 18159
  },
  {
    spoju: 747,
    sub_agency_id: 22,
    dopravce: 'ARRIVA autobusy a.s.',
    linek: 40,
    vozokm: 22319
  },
  {
    spoju: 481,
    sub_agency_id: 63,
    dopravce: 'ABOUT ME s.r.o.',
    linek: 8,
    vozokm: 4962
  }
]
```

**Vysvětlení:** `$match` vybere spoje jedoucí v referenční pracovní den – podmínka nad polem `service_dates` (pole dat) je
splněna, když pole obsahuje dané datum. `$group` podle `sub_agency_id` sečte spoje, množinou `$addToSet`
posbírá různé linky a sečte délky spojů; délka spoje je poslední hodnota `dist_km` ve vnořeném poli
(`$last: "$stop_times.dist_km"`). `$lookup` s vlastní pipeline doplní název dopravce z kolekce `routes`, kde je
uložen jako vnořené pole `sub_agencies` – proto `$unwind`, `$match` s `$expr` (porovnání s proměnnou `$$sid`)
a `$limit: 1`. `$project` vypočte počet linek (`$size`) a zaokrouhlí kilometry, `$sort` a `$limit` vrátí 10 největších.
Dotaz neobsahuje shard key, proto ho mongos rozešle na všechny tři shardy a výsledky sloučí.

**Interpretace:** Dopravní podnik hl. m. Prahy zajišťuje v pracovní den 28 509 spojů (asi 56 % všech) a ujede přes 335 tisíc
vozokilometrů. Zbytek sítě je rozdělen mezi desítky regionálních dopravců. Zajímavý je poměr km na spoj:
České dráhy mají méně spojů než ARRIVA CITY, ale o třetinu více kilometrů – vlaky jezdí dlouhé trasy,
zatímco městské autobusy krátké.

### Dotaz 3

**Zadání:** Kolik spojů jede v jednotlivých dnech období platnosti dat? Jak se liší pracovní dny, víkendy a státní svátek 17. 11.? Ke každému dni podíl vůči maximu období.

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 3`

```javascript
db.trips.aggregate([
  { $unwind: "$service_dates" },
  { $group: { _id: "$service_dates", spoju: { $sum: 1 } } },
  { $setWindowFields: {
      sortBy: { _id: 1 },
      output: { maximum: { $max: "$spoju", window: { documents: ["unbounded", "unbounded"] } } }
  } },
  { $project: {
      _id: 0,
      datum: { $dateToString: { date: "$_id", format: "%Y-%m-%d" } },
      den: { $arrayElemAt: [["ne", "po", "út", "st", "čt", "pá", "so"],
                            { $subtract: [{ $dayOfWeek: "$_id" }, 1] }] },
      spoju: 1,
      podil_z_maxima_pct: { $round: [{ $multiply: [{ $divide: ["$spoju", "$maximum"] }, 100] }, 1] }
  } },
  { $sort: { datum: 1 } }
])
```

**Výstup:**

```
[
  {
    spoju: 27379,
    datum: '2026-11-17',
    den: 'út',
    podil_z_maxima_pct: 53.5
  },
  {
    spoju: 51114,
    datum: '2026-11-18',
    den: 'st',
    podil_z_maxima_pct: 99.8
  },
  {
    spoju: 51222,
    datum: '2026-11-19',
    den: 'čt',
    podil_z_maxima_pct: 100
  },
  {
    spoju: 51131,
    datum: '2026-11-20',
    den: 'pá',
    podil_z_maxima_pct: 99.8
  },
  {
    spoju: 27059,
    datum: '2026-11-21',
    den: 'so',
    podil_z_maxima_pct: 52.8
  },
  {
    spoju: 26625,
    datum: '2026-11-22',
    den: 'ne',
    podil_z_maxima_pct: 52
  },
  {
    spoju: 51031,
    datum: '2026-11-23',
    den: 'po',
    podil_z_maxima_pct: 99.6
  },
  {
    spoju: 51066,
    datum: '2026-11-24',
    den: 'út',
    podil_z_maxima_pct: 99.7
  },
  {
    spoju: 51152,
    datum: '2026-11-25',
    den: 'st',
    podil_z_maxima_pct: 99.9
  },
  {
    spoju: 50998,
    datum: '2026-11-26',
    den: 'čt',
    podil_z_maxima_pct: 99.6
  },
  {
    spoju: 50989,
    datum: '2026-11-27',
    den: 'pá',
    podil_z_maxima_pct: 99.5
  },
  {
    spoju: 27770,
    datum: '2026-11-28',
    den: 'so',
    podil_z_maxima_pct: 54.2
  },
  {
    spoju: 27535,
    datum: '2026-11-29',
    den: 'ne',
    podil_z_maxima_pct: 53.8
  },
  {
    spoju: 50950,
    datum: '2026-11-30',
    den: 'po',
    podil_z_maxima_pct: 99.5
  }
]
```

**Vysvětlení:** `$unwind` rozbalí pole `service_dates`, takže z každého spoje vznikne tolik dokumentů, kolik dní jede.
`$group` podle data spočítá spoje v každém dni. Okenní funkce `$setWindowFields` s oknem přes celý výsledek
(`documents: ["unbounded", "unbounded"]`) přidá ke každému dni maximum za celé období, takže `$project` může
spočítat procentní podíl dne vůči nejsilnějšímu dni. `$dateToString` a `$dayOfWeek` převedou datum na text a den
v týdnu, `$arrayElemAt` vybere českou zkratku dne. Dotaz pracuje s polem dat, které vzniklo při přípravě dat
rozpadem týdenního kalendáře GTFS (`calendar.txt`) a výjimek (`calendar_dates.txt`).

**Interpretace:** V pracovní dny jede stabilně kolem 51 tisíc spojů, o víkendu jen 52–54 % tohoto počtu. Úterý 17. 11. (státní
svátek – Den boje za svobodu a demokracii) má 27 379 spojů, tedy víkendový rozsah provozu. Data tak potvrzují,
že PID o svátcích jezdí podle víkendových jízdních řádů, a určují středu 18. 11. jako vhodný referenční pracovní den
pro další dotazy.

### Dotaz 4

**Zadání:** Které zastávky mají v pracovní den nejvíce odjezdů? Odjezdy se sčítají přes všechna nástupiště zastávky (např. všechna stanoviště Florence), uvádí se i počet nástupišť a počet různých linek. Počítají se zastavení s možností nástupu (zastavení s pickup_type 1, kde nastoupit nelze, se vynechávají).

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 4`

```javascript
db.trips.aggregate([
  { $match: { service_dates: ISODate("2026-11-18T00:00:00Z") } },
  { $unwind: "$stop_times" },
  { $match: { "stop_times.pickup_type": { $ne: 1 } } },
  { $group: {
      _id: "$stop_times.stop_id",
      odjezdu: { $sum: 1 },
      linky: { $addToSet: "$route_id" }
  } },
  { $lookup: { from: "stops", localField: "_id", foreignField: "_id", as: "zastavka" } },
  { $unwind: "$zastavka" },
  { $group: {
      _id: "$zastavka.name",
      odjezdu: { $sum: "$odjezdu" },
      nastupist: { $sum: 1 },
      linky: { $push: "$linky" }
  } },
  { $project: {
      _id: 0,
      zastavka: "$_id",
      odjezdu: 1,
      nastupist: 1,
      linek: { $size: { $reduce: { input: "$linky", initialValue: [],
                                   in: { $setUnion: ["$$value", "$$this"] } } } }
  } },
  { $sort: { odjezdu: -1 } },
  { $limit: 10 }
])
```

**Výstup:**

```
[
  { odjezdu: 5004, nastupist: 15, zastavka: 'Želivského', linek: 28 },
  { odjezdu: 4451, nastupist: 16, zastavka: 'Kobylisy', linek: 38 },
  {
    odjezdu: 4411,
    nastupist: 16,
    zastavka: 'Smíchovské nádraží',
    linek: 42
  },
  { odjezdu: 4187, nastupist: 9, zastavka: 'Palmovka', linek: 37 },
  { odjezdu: 4066, nastupist: 10, zastavka: 'Lihovar', linek: 41 },
  { odjezdu: 4006, nastupist: 20, zastavka: 'Černý Most', linek: 32 },
  { odjezdu: 3610, nastupist: 19, zastavka: 'Letňany', linek: 21 },
  { odjezdu: 3595, nastupist: 9, zastavka: 'Anděl', linek: 25 },
  {
    odjezdu: 3494,
    nastupist: 7,
    zastavka: 'Karlovo náměstí',
    linek: 25
  },
  { odjezdu: 3350, nastupist: 11, zastavka: 'Florenc', linek: 37 }
]
```

**Vysvětlení:** `$match` vybere spoje referenčního dne, `$unwind` rozbalí vnořené pole `stop_times` (z asi 51 tisíc spojů
vznikne přes milion zastavení). Druhý `$match` vynechá zastavení, kde nelze nastoupit (`pickup_type: 1`).
První `$group` sečte odjezdy a množinu linek pro každé nástupiště (`stop_id`), `$lookup` doplní z kolekce `stops`
název zastávky (spojení přes `_id`, sharded → sharded). Druhý `$group` sloučí nástupiště stejné zastávky (např. všech
15 stanovišť Želivského) a `$reduce` se `$setUnion` sjednotí množiny linek ze všech nástupišť. Nejnáročnější dotaz
(asi 6 s): rozbalení milionu prvků probíhá paralelně na všech třech shardech, slučování na mongos.

**Interpretace:** Nejvíce odjezdů za pracovní den nemá centrum, ale přestupní uzly na okraji vnitřního města, kde se
příměstské autobusy potkávají s metrem: Želivského (5 004 odjezdů, 28 linek), Kobylisy, Smíchovské nádraží,
Palmovka. Z centrálních zastávek se do první desítky dostaly jen Anděl, Karlovo náměstí a Florenc. Pro plánování
to znamená, že kapacitně nejvíce exponované jsou terminály na rozhraní městské a regionální dopravy.

### Dotaz 5

**Zadání:** Jak se v pracovní den během dne mění počet vyjíždějících spojů tramvají a metra? Počet spojů podle hodiny odjezdu z výchozí zastávky (časy po půlnoci jsou v GTFS větší než 24:00, proto se hodina počítá modulo 24).

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 5`

```javascript
db.routes.aggregate([
  { $match: { route_type: { $in: [0, 1] } } },
  { $lookup: {
      from: "trips",
      localField: "_id",
      foreignField: "route_id",
      pipeline: [
        { $match: { service_dates: ISODate("2026-11-18T00:00:00Z") } },
        { $project: { _id: 0, odjezd_s: { $first: "$stop_times.dep_s" } } }
      ],
      as: "spoje"
  } },
  { $unwind: "$spoje" },
  { $group: {
      _id: { $mod: [{ $floor: { $divide: ["$spoje.odjezd_s", 3600] } }, 24] },
      tramvaj: { $sum: { $cond: [{ $eq: ["$route_type", 0] }, 1, 0] } },
      metro: { $sum: { $cond: [{ $eq: ["$route_type", 1] }, 1, 0] } }
  } },
  { $project: { _id: 0, hodina: "$_id", tramvaj: 1, metro: 1 } },
  { $sort: { hodina: 1 } }
])
```

**Výstup:**

```
[
  { tramvaj: 79, metro: 0, hodina: 0 },
  { tramvaj: 40, metro: 0, hodina: 1 },
  { tramvaj: 40, metro: 0, hodina: 2 },
  { tramvaj: 40, metro: 0, hodina: 3 },
  { tramvaj: 162, metro: 20, hodina: 4 },
  { tramvaj: 316, metro: 50, hodina: 5 },
  { tramvaj: 456, metro: 111, hodina: 6 },
  { tramvaj: 460, metro: 156, hodina: 7 },
  { tramvaj: 432, metro: 155, hodina: 8 },
  { tramvaj: 379, metro: 111, hodina: 9 },
  { tramvaj: 366, metro: 87, hodina: 10 },
  { tramvaj: 364, metro: 86, hodina: 11 },
  { tramvaj: 364, metro: 86, hodina: 12 },
  { tramvaj: 370, metro: 93, hodina: 13 },
  { tramvaj: 414, metro: 102, hodina: 14 },
  { tramvaj: 459, metro: 122, hodina: 15 },
  { tramvaj: 453, metro: 138, hodina: 16 },
  { tramvaj: 450, metro: 129, hodina: 17 },
  { tramvaj: 399, metro: 103, hodina: 18 },
  { tramvaj: 322, metro: 69, hodina: 19 },
  { tramvaj: 286, metro: 55, hodina: 20 },
  { tramvaj: 239, metro: 46, hodina: 21 },
  { tramvaj: 200, metro: 36, hodina: 22 },
  { tramvaj: 196, metro: 32, hodina: 23 }
]
```

**Vysvětlení:** Dotaz začíná nad malou kolekcí `routes` a vybere linky tramvají a metra (`route_type` 0 a 1).
`$lookup` s `localField`/`foreignField` a vnitřní pipeline najde jejich spoje v referenční den; protože
`foreignField` je `route_id` – první část shard key – mongos posílá každé vyhledání cíleně jen na shard, kde linka
leží. Vnitřní `$project` vezme čas odjezdu z první zastávky (`$first: "$stop_times.dep_s"`). Po `$unwind`
`$group` počítá hodinu jako `floor(sekundy / 3600) mod 24` – časy GTFS přes 24:00 (spoje po půlnoci) se tak
zařadí do správné hodiny – a podmíněně sčítá tramvajové a metrové spoje.

**Interpretace:** Tramvaje i metro mají dvě špičky – ranní (6–8 h) a odpolední (15–17 h). U metra je ranní špička výraznější
(156 spojů v 7 h proti 138 v 16 h), u tramvají jsou obě téměř stejné (460 a 459). Metro mezi 0 a 4 h nejezdí,
tramvaje drží noční provoz (40 spojů za hodinu). Sedlo mezi špičkami je u tramvají mělké (364 spojů), provoz
tedy přes den klesá jen asi o pětinu.

### Dotaz 6

**Zadání:** Které zastávky jsou do 500 m od středu Václavského náměstí? Pro každou zastávku vzdálenost nejbližšího nástupiště, počet nástupišť, tarifní pásmo a počet bezbariérových nástupišť. Používá index 2dsphere nad polem location.

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 6`

```javascript
db.stops.aggregate([
  { $geoNear: {
      near: { type: "Point", coordinates: [14.4275, 50.0814] },
      distanceField: "vzdalenost_m",
      maxDistance: 500,
      query: { location_type: 0, asw: { $exists: true } },
      spherical: true
  } },
  { $group: {
      _id: "$name",
      nejblizsi_m: { $min: "$vzdalenost_m" },
      nastupist: { $sum: 1 },
      pasma: { $addToSet: "$zone_id" },
      bezbarierovych: { $sum: { $cond: [{ $eq: ["$wheelchair_boarding", 1] }, 1, 0] } }
  } },
  { $project: {
      _id: 0,
      zastavka: "$_id",
      nejblizsi_m: { $round: ["$nejblizsi_m", 0] },
      nastupist: 1,
      pasma: 1,
      bezbarierovych: 1
  } },
  { $sort: { nejblizsi_m: 1 } }
])
```

**Výstup:**

```
[
  {
    nastupist: 2,
    pasma: [ 'P' ],
    bezbarierovych: 2,
    zastavka: 'Václavské náměstí',
    nejblizsi_m: 141
  },
  {
    nastupist: 8,
    pasma: [ 'P' ],
    bezbarierovych: 6,
    zastavka: 'Muzeum',
    nejblizsi_m: 278
  },
  {
    nastupist: 4,
    pasma: [ 'P' ],
    bezbarierovych: 4,
    zastavka: 'Můstek',
    nejblizsi_m: 317
  },
  {
    nastupist: 2,
    pasma: [ 'P' ],
    bezbarierovych: 2,
    zastavka: 'Vodičkova',
    nejblizsi_m: 328
  },
  {
    nastupist: 3,
    pasma: [ '0', 'P' ],
    bezbarierovych: 0,
    zastavka: 'Hlavní nádraží',
    nejblizsi_m: 447
  },
  {
    nastupist: 2,
    pasma: [ 'P' ],
    bezbarierovych: 2,
    zastavka: 'Jindřišská',
    nejblizsi_m: 452
  },
  {
    nastupist: 1,
    pasma: [ 'P' ],
    bezbarierovych: 0,
    zastavka: 'Ve Smečkách',
    nejblizsi_m: 465
  }
]
```

**Vysvětlení:** `$geoNear` musí být první fází pipeline a používá index `2dsphere` nad polem `location` (GeoJSON bod
[délka, šířka]). Vrací dokumenty seřazené podle vzdálenosti od zadaného bodu (střed Václavského náměstí)
do 500 m a vzdálenost v metrech ukládá do pole `vzdalenost_m`. Parametr `query` omezí výsledek na nástupiště
(`location_type: 0`) se skutečným číslem ASW (bez technických bodů). Na shardované kolekci `stops` mongos
pošle dotaz na všechny shardy a sloučí výsledky podle vzdálenosti. `$group` sloučí nástupiště podle názvu,
`$addToSet` posbírá pásma a podmíněný `$sum` spočítá bezbariérová nástupiště.

**Interpretace:** V okruhu 500 m od středu Václavského náměstí je 7 zastávek s 22 nástupišti. Všechny leží v pásmu P,
jen Hlavní nádraží má i pásmo 0 (vlakové nástupiště). Bezbariérový přístup má většina nástupišť,
výjimkou je Hlavní nádraží (0 ze 3 v datech označených) a Ve Smečkách – i v historickém centru tedy existují
nástupiště bez informace nebo s bariérou.

### Dotaz 7

**Zadání:** Navazuje na dotaz 6. Které linky obsluhují zastávky do 500 m od středu Václavského náměstí a kolikrát za pracovní den v této oblasti zastaví? U každé linky druh dopravy a seznam zastávek v oblasti.

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 7`

```javascript
db.stops.aggregate([
  { $geoNear: {
      near: { type: "Point", coordinates: [14.4275, 50.0814] },
      distanceField: "vzdalenost_m",
      maxDistance: 500,
      query: { location_type: 0, asw: { $exists: true } },
      spherical: true
  } },
  { $lookup: {
      from: "trips",
      localField: "_id",
      foreignField: "stop_times.stop_id",
      pipeline: [
        { $match: { service_dates: ISODate("2026-11-18T00:00:00Z") } },
        { $project: { _id: 0, route_id: 1 } }
      ],
      as: "spoje"
  } },
  { $unwind: "$spoje" },
  { $group: {
      _id: "$spoje.route_id",
      zastaveni: { $sum: 1 },
      zastavky: { $addToSet: "$name" }
  } },
  { $lookup: { from: "routes", localField: "_id", foreignField: "_id", as: "linka" } },
  { $unwind: "$linka" },
  { $project: {
      _id: 0,
      linka: "$linka.short_name",
      druh: "$linka.mode",
      nocni: "$linka.is_night",
      zastaveni: 1,
      zastavky: 1
  } },
  { $sort: { druh: 1, zastaveni: -1 } }
])
```

**Výstup:**

```
[
  {
    zastaveni: 38,
    zastavky: [ 'Muzeum', 'Hlavní nádraží' ],
    linka: '905',
    druh: 'autobus',
    nocni: true
  },
  {
    zastaveni: 36,
    zastavky: [ 'Muzeum', 'Hlavní nádraží' ],
    linka: '911',
    druh: 'autobus',
    nocni: true
  },
  {
    zastaveni: 23,
    zastavky: [ 'Hlavní nádraží', 'Muzeum', 'Ve Smečkách' ],
    linka: '907',
    druh: 'autobus',
    nocni: true
  },
  {
    zastaveni: 20,
    zastavky: [ 'Hlavní nádraží', 'Muzeum', 'Ve Smečkách' ],
    linka: '908',
    druh: 'autobus',
    nocni: true
  },
  {
    zastaveni: 9,
    zastavky: [ 'Ve Smečkách' ],
    linka: '904',
    druh: 'autobus',
    nocni: true
  },
  {
    zastaveni: 9,
    zastavky: [ 'Ve Smečkách' ],
    linka: '910',
    druh: 'autobus',
    nocni: true
  },
  {
    zastaveni: 1040,
    zastavky: [ 'Muzeum', 'Můstek' ],
    linka: 'A',
    druh: 'metro',
    nocni: false
  },
  {
    zastaveni: 668,
    zastavky: [ 'Muzeum' ],
    linka: 'C',
    druh: 'metro',
    nocni: false
  },
  {
    zastaveni: 597,
    zastavky: [ 'Můstek' ],
    linka: 'B',
    druh: 'metro',
    nocni: false
  },
  {
    zastaveni: 1305,
    zastavky: [ 'Jindřišská', 'Václavské náměstí', 'Vodičkova' ],
    linka: '9',
    druh: 'tramvaj',
    nocni: false
  ... (zkráceno, celkem 28 linek: 6 nočních autobusů, 3 linky metra, 19 tramvajových linek)
```

**Vysvětlení:** Navazuje na dotaz 6 – stejný `$geoNear` určí nástupiště v okolí. `$lookup` s `foreignField:
"stop_times.stop_id"` hledá v kolekci `trips` spoje, jejichž vnořené pole zastavení obsahuje dané nástupiště;
využívá multikey index `stop_times.stop_id_1` vytvořený init skriptem. Protože podmínka neobsahuje shard key,
každé vyhledání jde na všechny shardy. Vnitřní pipeline omezí spoje na referenční den a vrátí jen `route_id`.
`$unwind` a `$group` spočítají zastavení podle linky, druhý `$lookup` do neshardované kolekce `routes` doplní
označení linky a druh dopravy, `$sort` řadí podle druhu a počtu zastavení.

**Interpretace:** Oblast obsluhuje 28 linek. Nejvíce zastavení má tramvajová linka 9 (1 305) a metro A (1 040) – metro A
zastavuje ve dvou stanicích oblasti (Muzeum, Můstek). Tramvaje v oblasti zastavují častěji než metro, ale metro
převeze více lidí na spoj. V noci oblast obsluhuje 6 nočních tramvají (91–98) a 6 nočních autobusů (904–911),
což potvrzuje roli Václavského náměstí jako hlavního nočního přestupního uzlu.

### Dotaz 8

**Zadání:** Které linky povrchové dopravy (tramvaj, autobus, trolejbus) jsou v pracovní den nejrychlejší a nejpomalejší? Průměrná cestovní rychlost = délka spoje / doba jízdy z první do poslední zastávky; jen linky s alespoň 20 spoji. Průměr podle druhu dopravy.

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 8`

```javascript
db.trips.aggregate([
  { $match: { service_dates: ISODate("2026-11-18T00:00:00Z") } },
  { $project: {
      route_id: 1,
      km: { $last: "$stop_times.dist_km" },
      minut: { $divide: [{ $subtract: [{ $last: "$stop_times.arr_s" },
                                      { $first: "$stop_times.dep_s" }] }, 60] }
  } },
  { $match: { km: { $gt: 0 }, minut: { $gt: 0 } } },
  { $group: { _id: "$route_id", spoju: { $sum: 1 }, km: { $avg: "$km" }, minut: { $avg: "$minut" } } },
  { $match: { spoju: { $gte: 20 } } },
  { $lookup: { from: "routes", localField: "_id", foreignField: "_id", as: "r" } },
  { $unwind: "$r" },
  { $match: { "r.route_type": { $in: [0, 3, 11] } } },
  { $project: {
      _id: 0,
      linka: "$r.short_name",
      druh: "$r.mode",
      spoju: 1,
      delka_km: { $round: ["$km", 1] },
      jizda_min: { $round: ["$minut", 0] },
      rychlost_kmh: { $round: [{ $divide: ["$km", { $divide: ["$minut", 60] }] }, 1] }
  } },
  { $facet: {
      nejrychlejsi: [ { $sort: { rychlost_kmh: -1 } }, { $limit: 5 } ],
      nejpomalejsi: [ { $sort: { rychlost_kmh: 1 } }, { $limit: 5 } ],
      prumer_podle_druhu: [
        { $group: { _id: "$druh", linek: { $sum: 1 }, rychlost_kmh: { $avg: "$rychlost_kmh" } } },
        { $project: { _id: 0, druh: "$_id", linek: 1, rychlost_kmh: { $round: ["$rychlost_kmh", 1] } } },
        { $sort: { rychlost_kmh: -1 } }
      ]
  } }
])
```

**Výstup:**

```
[
  {
    nejrychlejsi: [
      {
        spoju: 46,
        linka: '379',
        druh: 'autobus',
        delka_km: 17.7,
        jizda_min: 17,
        rychlost_kmh: 62.4
      },
      {
        spoju: 33,
        linka: '412',
        druh: 'autobus',
        delka_km: 60.6,
        jizda_min: 62,
        rychlost_kmh: 58.8
      },
      {
        spoju: 43,
        linka: '393',
        druh: 'autobus',
        delka_km: 60.4,
        jizda_min: 63,
        rychlost_kmh: 57.8
      },
      {
        spoju: 45,
        linka: '404',
        druh: 'autobus',
        delka_km: 55.6,
        jizda_min: 59,
        rychlost_kmh: 56.7
      },
      {
        spoju: 23,
        linka: '402',
        druh: 'autobus',
        delka_km: 98.3,
        jizda_min: 105,
        rychlost_kmh: 56.3
      }
    ],
    nejpomalejsi: [
      {
        spoju: 506,
        linka: 'X9',
        druh: 'autobus',
        delka_km: 1.6,
        jizda_min: 8,
        rychlost_kmh: 12
      },
      {
        spoju: 116,
        linka: '194',
        druh: 'autobus',
        delka_km: 4.1,
        jizda_min: 21,
        rychlost_kmh: 12
      },
      {
        spoju: 62,
        linka: '148',
        druh: 'autobus',
        delka_km: 4,
        jizda_min: 16,
        rychlost_kmh: 14.8
      },
      {
        spoju: 53,
        linka: '249',
        druh: 'autobus',
        delka_km: 1.5,
        jizda_min: 6,
        rychlost_kmh: 15.3
      },
      {
        spoju: 34,
        linka: '153',
        druh: 'autobus',
        delka_km: 9,
        jizda_min: 35,
        rychlost_kmh: 15.4
      }
    ],
    prumer_podle_druhu: [
      { linek: 485, druh: 'autobus', rychlost_kmh: 31.5 },
      { linek: 6, druh: 'trolejbus', rychlost_kmh: 22.2 },
      { linek: 37, druh: 'tramvaj', rychlost_kmh: 19.2 }
    ]
  }
]
```

**Vysvětlení:** Po výběru spojů referenčního dne `$project` vypočte pro každý spoj délku (`$last` z `dist_km`) a dobu jízdy
v minutách (poslední příjezd `$last` minus první odjezd `$first`, obojí v sekundách od půlnoci). `$match`
vyřadí spoje s nulovou délkou nebo dobou. `$group` zprůměruje délku a dobu za linku, `$match` ponechá linky
s alespoň 20 spoji (vyloučí okrajové linky s několika spoji). `$lookup` doplní druh dopravy a `$match` ponechá
povrchovou dopravu. `$facet` pak ze stejného mezivýsledku vytvoří tři pohledy: 5 nejrychlejších,
5 nejpomalejších linek a průměrnou rychlost podle druhu dopravy.

**Interpretace:** Nejrychlejší jsou příměstské autobusy jezdící po dálnicích a silnicích I. třídy (379, 412, 393) s průměrem
přes 56 km/h. Nejpomalejší jsou krátké městské linky – náhradní doprava X9 (12 km/h) a linky 194, 148, 249, 153
s délkou 1,5–9 km. Tramvaje mají průměrnou cestovní rychlost 19,2 km/h, trolejbusy 22,2 km/h. Průměr autobusů
(31,5 km/h) je nadsazený regionálními linkami; pro srovnání městské dopravy by bylo nutné autobusy rozdělit
podle příznaku `is_regional`.

### Dotaz 9

**Zadání:** Jak dostupná je síť pro cestující na vozíku? Podíl spojů s garantovaným bezbariérovým vozidlem podle druhu dopravy (pracovní den) a v témže výsledku podíl bezbariérových nástupišť podle tarifního pásma (spojení dvou kolekcí $unionWith).

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 9`

```javascript
db.trips.aggregate([
  { $match: { service_dates: ISODate("2026-11-18T00:00:00Z") } },
  { $group: {
      _id: "$route_id",
      spoju: { $sum: 1 },
      bezbarierovych: { $sum: { $cond: [{ $eq: ["$wheelchair_accessible", 1] }, 1, 0] } }
  } },
  { $lookup: { from: "routes", localField: "_id", foreignField: "_id", as: "r" } },
  { $unwind: "$r" },
  { $group: {
      _id: { typ: "spoje", skupina: "$r.mode" },
      celkem: { $sum: "$spoju" },
      bezbarierovych: { $sum: "$bezbarierovych" }
  } },
  { $unionWith: {
      coll: "stops",
      pipeline: [
        { $match: { location_type: 0, asw: { $exists: true } } },
        { $unwind: "$zones" },
        { $group: {
            _id: { typ: "nastupiste", skupina: { $concat: ["pásmo ", "$zones"] } },
            celkem: { $sum: 1 },
            bezbarierovych: { $sum: { $cond: [{ $eq: ["$wheelchair_boarding", 1] }, 1, 0] } }
        } }
      ]
  } },
  { $project: {
      _id: 0,
      typ: "$_id.typ",
      skupina: "$_id.skupina",
      celkem: 1,
      bezbarierovych: 1,
      podil_pct: { $round: [{ $multiply: [{ $divide: ["$bezbarierovych", "$celkem"] }, 100] }, 1] }
  } },
  { $sort: { typ: 1, podil_pct: -1 } }
])
```

**Výstup:**

```
[
  {
    celkem: 3511,
    bezbarierovych: 727,
    typ: 'nastupiste',
    skupina: 'pásmo P',
    podil_pct: 20.7
  },
  {
    celkem: 339,
    bezbarierovych: 53,
    typ: 'nastupiste',
    skupina: 'pásmo 0',
    podil_pct: 15.6
  },
  {
    celkem: 535,
    bezbarierovych: 39,
    typ: 'nastupiste',
    skupina: 'pásmo B',
    podil_pct: 7.3
  },
  {
    celkem: 1214,
    bezbarierovych: 49,
    typ: 'nastupiste',
    skupina: 'pásmo 1',
    podil_pct: 4
  },
  {
    celkem: 1331,
    bezbarierovych: 51,
    typ: 'nastupiste',
    skupina: 'pásmo 4',
    podil_pct: 3.8
  },
  {
    celkem: 887,
    bezbarierovych: 34,
    typ: 'nastupiste',
    skupina: 'pásmo 2',
    podil_pct: 3.8
  },
  {
    celkem: 1048,
    bezbarierovych: 27,
    typ: 'nastupiste',
    skupina: 'pásmo 3',
    podil_pct: 2.6
  },
  {
    celkem: 789,
    bezbarierovych: 20,
    typ: 'nastupiste',
    skupina: 'pásmo 10',
    podil_pct: 2.5
  },
  {
    celkem: 1745,
    bezbarierovych: 38,
    typ: 'nastupiste',
    skupina: 'pásmo 6',
    podil_pct: 2.2
  },
  {
    celkem: 146,
    bezbarierovych: 3,
    typ: 'nastupiste',
    skupina: 'pásmo 12',
    podil_pct: 2.1
  },
  {
    celkem: 1082,
    bezbarierovych: 22,
    typ: 'nastupiste',
    skupina: 'pásmo 9',
    podil_pct: 2
  },
  {
    celkem: 1639,
    bezbarierovych: 33,
    typ: 'nastupiste',
    skupina: 'pásmo 5',
    podil_pct: 2
  },
  {
    celkem: 1619,
    bezbarierovych: 29,
    typ: 'nastupiste',
    skupina: 'pásmo 8',
    podil_pct: 1.8
  },
  {
    celkem: 1940,
    bezbarierovych: 24,
    typ: 'nastupiste',
    skupina: 'pásmo 7',
    podil_pct: 1.2
  },
  {
    celkem: 293,
    bezbarierovych: 2,
    typ: 'nastupiste',
    skupina: 'pásmo 11',
    podil_pct: 0.7
  },
  {
    celkem: 19,
    bezbarierovych: 0,
    typ: 'nastupiste',
    skupina: 'pásmo 13',
    podil_pct: 0
  },
  {
    celkem: 1701,
    bezbarierovych: 1701,
    typ: 'spoje',
    skupina: 'trolejbus',
    podil_pct: 100
  },
  {
    celkem: 1787,
    bezbarierovych: 1787,
    typ: 'spoje',
    skupina: 'metro',
    podil_pct: 100
  },
  {
    celkem: 223,
    bezbarierovych: 223,
    typ: 'spoje',
    skupina: 'přívoz',
    podil_pct: 100
  },
  {
    celkem: 37097,
    bezbarierovych: 36148,
    typ: 'spoje',
    skupina: 'autobus',
    podil_pct: 97.4
  },
  {
    celkem: 2852,
    bezbarierovych: 2440,
    typ: 'spoje',
    skupina: 'vlak',
    podil_pct: 85.6
  },
  {
    celkem: 7286,
    bezbarierovych: 4963,
    typ: 'spoje',
    skupina: 'tramvaj',
    podil_pct: 68.1
  },
  {
    celkem: 168,
    bezbarierovych: 0,
    typ: 'spoje',
    skupina: 'lanovka',
    podil_pct: 0
  }
]
```

**Vysvětlení:** První část pracuje s kolekcí `trips`: spoje referenčního dne seskupí podle linky a spočítá spoje
s `wheelchair_accessible: 1` (garantované bezbariérové vozidlo). `$lookup` doplní druh dopravy a druhý `$group`
sečte hodnoty podle druhu. `$unionWith` připojí k výsledku výstup druhé pipeline nad kolekcí `stops`: nástupiště
(bez technických bodů) se rozbalí podle pole `zones` (`$unwind`) a pro každé pásmo se spočítá podíl bezbariérových
(`wheelchair_boarding: 1`). Výsledkem je jedna tabulka nad dvěma kolekcemi, sjednocená společným `$project`
(výpočet procent) a `$sort`.

**Interpretace:** Vozidla jsou bezbariérová ve velké většině spojů – metro, trolejbusy a přívozy na 100 %, autobusy na 97 %,
tramvaje na 68 % (stále jezdí starší typy vozů). Lanovka bezbariérová není. Nástupiště mají v datech
bezbariérovost označenou výrazně méně: v pásmu P 20,7 %, mimo Prahu jen 1–4 %. Hodnota 0 však v GTFS znamená
„bez informace“, ne „bariérové“ (viz notebook), takže nízký podíl mimo Prahu je spíše mezerou v datech než
skutečným stavem. Pro cestující na vozíku je tak limitujícím článkem informace o zastávce, ne vozidlo.

### Dotaz 10

**Zadání:** Jak často jezdí tramvajová linka 22 během pracovního dne? Interval mezi po sobě jdoucími odjezdy ze zastávky I. P. Pavlova v jednom směru, souhrnně po hodinách (průměrný a nejdelší interval). Interval se počítá okenní funkcí $shift.

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 10`

```javascript
const ipp = db.stops.distinct("_id", { name: "I. P. Pavlova", location_type: 0 });
db.trips.aggregate([
  { $match: { route_id: "L22", direction_id: 0,
              service_dates: ISODate("2026-11-18T00:00:00Z"),
              "stop_times.stop_id": { $in: ipp } } },
  { $unwind: "$stop_times" },
  { $match: { "stop_times.stop_id": { $in: ipp } } },
  { $project: { _id: 0, nastupiste: "$stop_times.stop_id", odjezd_s: "$stop_times.dep_s" } },
  { $setWindowFields: {
      partitionBy: "$nastupiste",
      sortBy: { odjezd_s: 1 },
      output: { predchozi_s: { $shift: { output: "$odjezd_s", by: -1 } } }
  } },
  { $match: { predchozi_s: { $ne: null } } },
  { $set: { interval_min: { $divide: [{ $subtract: ["$odjezd_s", "$predchozi_s"] }, 60] } } },
  { $group: {
      _id: { $mod: [{ $floor: { $divide: ["$odjezd_s", 3600] } }, 24] },
      odjezdu: { $sum: 1 },
      interval_prumer_min: { $avg: "$interval_min" },
      interval_max_min: { $max: "$interval_min" }
  } },
  { $project: {
      _id: 0,
      hodina: "$_id",
      odjezdu: 1,
      interval_prumer_min: { $round: ["$interval_prumer_min", 1] },
      interval_max_min: 1
  } },
  { $sort: { hodina: 1 } }
])
```

**Výstup:**

```
[
  {
    odjezdu: 1,
    interval_max_min: 10,
    hodina: 0,
    interval_prumer_min: 10
  },
  {
    odjezdu: 2,
    interval_max_min: 20,
    hodina: 5,
    interval_prumer_min: 17.5
  },
  {
    odjezdu: 8,
    interval_max_min: 20,
    hodina: 6,
    interval_prumer_min: 7.9
  },
  {
    odjezdu: 14,
    interval_max_min: 6,
    hodina: 7,
    interval_prumer_min: 4.3
  },
  {
    odjezdu: 15,
    interval_max_min: 4,
    hodina: 8,
    interval_prumer_min: 4
  },
  {
    odjezdu: 13,
    interval_max_min: 5,
    hodina: 9,
    interval_prumer_min: 4.7
  },
  {
    odjezdu: 12,
    interval_max_min: 5,
    hodina: 10,
    interval_prumer_min: 5
  },
  {
    odjezdu: 12,
    interval_max_min: 5,
    hodina: 11,
    interval_prumer_min: 5
  },
  {
    odjezdu: 12,
    interval_max_min: 5,
    hodina: 12,
    interval_prumer_min: 5
  },
  {
    odjezdu: 12,
    interval_max_min: 5,
    hodina: 13,
    interval_prumer_min: 5
  },
  {
    odjezdu: 12,
    interval_max_min: 5,
    hodina: 14,
    interval_prumer_min: 5
  },
  {
    odjezdu: 14,
    interval_max_min: 5,
    hodina: 15,
    interval_prumer_min: 4.2
  },
  {
    odjezdu: 15,
    interval_max_min: 4,
    hodina: 16,
    interval_prumer_min: 4
  },
  {
    odjezdu: 15,
    interval_max_min: 4,
    hodina: 17,
    interval_prumer_min: 4
  },
  {
    odjezdu: 14,
    interval_max_min: 5,
    hodina: 18,
    interval_prumer_min: 4.4
  },
  {
    odjezdu: 11,
    interval_max_min: 6,
    hodina: 19,
    interval_prumer_min: 5.1
  },
  {
    odjezdu: 8,
    interval_max_min: 8,
    hodina: 20,
    interval_prumer_min: 7.4
  },
  {
    odjezdu: 8,
    interval_max_min: 8,
    hodina: 21,
    interval_prumer_min: 7.5
  },
  {
    odjezdu: 6,
    interval_max_min: 10,
    hodina: 22,
    interval_prumer_min: 9.5
  },
  {
    odjezdu: 6,
    interval_max_min: 10,
    hodina: 23,
    interval_prumer_min: 10
  }
]
```

**Vysvětlení:** Dotaz má dva příkazy. `distinct` nejprve získá `_id` všech nástupišť zastávky I. P. Pavlova. Agregace
pak vybere spoje linky L22 ve směru 0 v referenční den, které některým z těchto nástupišť projíždějí – podmínka
`route_id` je součástí shard key, takže dotaz jde jen na jeden shard. `$unwind` a druhý `$match` ponechají jen
zastavení na I. P. Pavlova. Okenní funkce `$setWindowFields` s `$shift` (by: -1) přidá ke každému odjezdu čas
předchozího odjezdu ze stejného nástupiště (`partitionBy`), seřazeno podle času. Rozdíl dává interval, který
`$group` agreguje po hodinách (průměr a maximum).

**Interpretace:** Linka 22 jezdí v pracovní den ve špičkách (7–8 h a 15–18 h) v intervalu 4 minut, přes den po 5 minutách
a večer se interval prodlužuje na 7,5–10 minut. Nejdelší interval přes den nepřesáhne 5–6 minut, což odpovídá
taktovému jízdnímu řádu páteřní tramvajové linky. Dotaz lze použít pro libovolnou linku a zastávku
– například pro hledání míst, kde je interval nepravidelný.

### Dotaz 11

**Zadání:** Kolik zastávek (uzlů) leží v jednotlivých tarifních pásmech a kolik z nich je hraničních? Hraniční uzel patří do více pásem: buď má nástupiště se zone_id typu "P,0", nebo jeho nástupiště leží v různých pásmech. Pásma seřazená od centra (P, 0, B, 1, 2 …), ke každému pásmu tři příklady hraničních zastávek.

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 11`

```javascript
db.stops.aggregate([
  { $match: { location_type: 0, asw: { $exists: true }, "zones.0": { $exists: true } } },
  { $group: { _id: "$asw.node_id", nazev: { $first: "$name" }, zones: { $push: "$zones" } } },
  { $set: { zones: { $reduce: { input: "$zones", initialValue: [],
                                in: { $setUnion: ["$$value", "$$this"] } } } } },
  { $set: { pocet_pasem: { $size: "$zones" } } },
  { $unwind: "$zones" },
  { $group: {
      _id: "$zones",
      zastavek: { $sum: 1 },
      hranicnich: { $sum: { $cond: [{ $gt: ["$pocet_pasem", 1] }, 1, 0] } },
      priklady_hranicnich: { $addToSet: { $cond: [{ $gt: ["$pocet_pasem", 1] }, "$nazev", null] } }
  } },
  { $set: { poradi: { $switch: {
      branches: [
        { case: { $eq: ["$_id", "P"] }, then: -1 },
        { case: { $eq: ["$_id", "B"] }, then: 0.5 }
      ],
      default: { $toInt: "$_id" }
  } } } },
  { $project: {
      _id: 0,
      pasmo: "$_id",
      zastavek: 1,
      hranicnich: 1,
      podil_hranicnich_pct: { $round: [{ $multiply: [{ $divide: ["$hranicnich", "$zastavek"] }, 100] }, 1] },
      priklady_hranicnich: { $slice: [{ $sortArray: {
          input: { $filter: { input: "$priklady_hranicnich", cond: { $ne: ["$$this", null] } } },
          sortBy: 1 } }, 3] },
      poradi: 1
  } },
  { $sort: { poradi: 1 } },
  { $unset: "poradi" }
])
```

**Výstup:**

```
[
  {
    zastavek: 1374,
    hranicnich: 322,
    pasmo: 'P',
    podil_hranicnich_pct: 23.4,
    priklady_hranicnich: [ 'Amforová', 'Bakovská', 'Baně' ]
  },
  {
    zastavek: 132,
    hranicnich: 122,
    pasmo: '0',
    podil_hranicnich_pct: 92.4,
    priklady_hranicnich: [ 'Amforová', 'Brumlovka', 'Budějovická' ]
  },
  {
    zastavek: 231,
    hranicnich: 207,
    pasmo: 'B',
    podil_hranicnich_pct: 89.6,
    priklady_hranicnich: [ 'Bakovská', 'Baně', 'Bazar' ]
  },
  {
    zastavek: 534,
    hranicnich: 39,
    pasmo: '1',
    podil_hranicnich_pct: 7.3,
    priklady_hranicnich: [
      'Dobřichovice,pošta',
      'Dobřichovice,rozc.Karlík',
      'Jíloviště,hl.sil.'
    ]
  },
  {
    zastavek: 419,
    hranicnich: 92,
    pasmo: '2',
    podil_hranicnich_pct: 22,
    priklady_hranicnich: [
      'Brandýs n.L.-St.Bol.,Baumit',
      'Brandýs n.L.-St.Bol.,Brázdimská',
      'Brandýs n.L.-St.Bol.,Continental'
    ]
  },
  {
    zastavek: 477,
    hranicnich: 91,
    pasmo: '3',
    podil_hranicnich_pct: 19.1,
    priklady_hranicnich: [ 'Beroun,Brožíkova', 'Beroun,Hostim', 'Beroun,Hostímská' ]
  },
  {
    zastavek: 610,
    hranicnich: 49,
    pasmo: '4',
    podil_hranicnich_pct: 8,
    priklady_hranicnich: [ 'Beroun,Brožíkova', 'Beroun,Hostim', 'Beroun,Hostímská' ]
  },
  {
    zastavek: 783,
    hranicnich: 39,
    pasmo: '5',
    podil_hranicnich_pct: 5,
    priklady_hranicnich: [ 'Budiměřice', 'Budiměřice,Šlotava', 'Břežany I' ]
  },
  {
    zastavek: 821,
    hranicnich: 41,
    pasmo: '6',
    podil_hranicnich_pct: 5,
    priklady_hranicnich: [ 'Budiměřice', 'Budiměřice,Šlotava', 'Bzová' ]
  },
  {
    zastavek: 867,
    hranicnich: 42,
    pasmo: '7',
    podil_hranicnich_pct: 4.8,
    priklady_hranicnich: [ 'Bzová', 'Bzová,Bezovka', 'Bílkovice' ]
  },
  {
    zastavek: 786,
    hranicnich: 35,
    pasmo: '8',
    podil_hranicnich_pct: 4.5,
    priklady_hranicnich: [ 'Bechov', 'Březovice', 'Cheznovice,ObÚ' ]
  },
  {
    zastavek: 522,
    hranicnich: 13,
    pasmo: '9',
    podil_hranicnich_pct: 2.5,
    priklady_hranicnich: [ 'Bechov', 'Obrubce', 'Obrubce,hl.sil.' ]
  },
  {
    zastavek: 386,
    hranicnich: 0,
    pasmo: '10',
    podil_hranicnich_pct: 0,
    priklady_hranicnich: []
  },
  {
    zastavek: 152,
    hranicnich: 0,
    pasmo: '11',
    podil_hranicnich_pct: 0,
    priklady_hranicnich: []
  },
  {
    zastavek: 75,
    hranicnich: 0,
    pasmo: '12',
    podil_hranicnich_pct: 0,
    priklady_hranicnich: []
  },
  {
    zastavek: 10,
    hranicnich: 0,
    pasmo: '13',
    podil_hranicnich_pct: 0,
    priklady_hranicnich: []
  }
]
```

**Vysvětlení:** `$match` vybere nástupiště s číslem ASW a s aspoň jedním pásmem (`"zones.0": { $exists: true }`).
První `$group` sloučí nástupiště podle uzlu ASW (`asw.node_id` – jedna zastávka) a nasbírá jejich pole pásem,
`$reduce` se `$setUnion` z nich vytvoří množinu všech pásem uzlu. Uzel s více pásmy je hraniční. Po `$unwind`
druhý `$group` spočítá uzly a hraniční uzly v každém pásmu a posbírá názvy hraničních uzlů (`$cond` vrací
`null` pro ostatní, ty pak `$filter` odstraní). `$switch` vytvoří pořadí pásem od centra (P, 0, B, 1, 2 …),
`$sortArray` a `$slice` vyberou tři příklady a `$unset` pomocné pole odstraní.

**Interpretace:** Pásma 0 a B jsou téměř celá hraniční (92 % a 90 % uzlů) – v datech se vyskytují spolu s pásmem P na okraji
Prahy a fungují jako přechodový prstenec mezi městským a regionálním tarifem. V pásmu P je hraničních 23 % uzlů.
Ve vnějších pásmech 1–9 je hraničních 2–22 % uzlů, nejvíce v pásmech 2 a 3. Nejvzdálenější pásma 10–13 hraniční
uzly nemají. Kolem Prahy tak existuje široký pás zastávek zařazených do dvou pásem současně, což je potřeba
zohlednit při výpočtu ceny jízdenky mezi městským a regionálním tarifem.

### Dotaz 12

**Zadání:** Je zvolený shard key kolekce trips vhodný? Porovnání tří kandidátů pomocí analyzeShardKey (vlastnosti klíče: počet různých hodnot, jedinečnost, četnost nejčastější hodnoty, monotónnost). Hodnotí se všechny dokumenty kolekce.

**Uživatel:** `admin` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 12`

```javascript
const kandidati = [
  { _id: 1 },
  { route_id: "hashed" },
  { route_id: "hashed", _id: 1 }
];
kandidati.map(k => {
  try {
    const r = db.adminCommand({
      analyzeShardKey: "pid.trips",
      key: k,
      keyCharacteristics: true,
      readWriteDistribution: false,
      sampleSize: 85952
    });
    const c = r.keyCharacteristics;
    return {
      klic: JSON.stringify(k),
      dokumentu: c.numDocsSampled ?? c.numDocsTotal,
      ruznych_hodnot: c.numDistinctValues,
      jedinecny: c.isUnique,
      nejcastejsi_hodnota_cetnost: c.mostCommonValues?.[0]?.frequency,
      monotonnost: c.monotonicity?.type,
      prum_velikost_dokumentu_B: c.avgDocSizeBytes
    };
  } catch (e) {
    return { klic: JSON.stringify(k), chyba: e.message };
  }
})
```

**Výstup:**

```
[
  {
    klic: '{"_id":1}',
    dokumentu: Long('85952'),
    ruznych_hodnot: Long('85952'),
    jedinecny: true,
    nejcastejsi_hodnota_cetnost: Long('1'),
    monotonnost: 'monotonic',
    prum_velikost_dokumentu_B: Long('3946')
  },
  {
    klic: '{"route_id":"hashed"}',
    dokumentu: Long('85952'),
    ruznych_hodnot: Long('871'),
    jedinecny: false,
    nejcastejsi_hodnota_cetnost: Long('1276'),
    monotonnost: 'not monotonic',
    prum_velikost_dokumentu_B: Long('3946')
  },
  {
    klic: '{"route_id":"hashed","_id":1}',
    dokumentu: Long('85952'),
    ruznych_hodnot: Long('85952'),
    jedinecny: false,
    nejcastejsi_hodnota_cetnost: Long('1'),
    monotonnost: 'not monotonic',
    prum_velikost_dokumentu_B: Long('3946')
  }
]
```

**Vysvětlení:** `analyzeShardKey` (MongoDB 7.0+) vyhodnotí vlastnosti kandidátního shard key nad skutečnými daty
(`keyCharacteristics`); `sampleSize` nastavený na počet dokumentů vynutí vyhodnocení celé kolekce. Pro každý
kandidát vrací počet různých hodnot (kardinalitu), jedinečnost, četnost nejčastější hodnoty a monotónnost
(zda hodnota klíče roste s pořadím vkládání). Kandidát musí mít podpůrný index: `{ _id: 1 }` využívá index `_id`,
oba hashované kandidáty index shard key `{ route_id: "hashed", _id: 1 }`. Rozložení čtení a zápisů
(`readWriteDistribution`) není zapnuté, protože vyžaduje předchozí vzorkování dotazů (`configureQueryAnalyzer`).
Dotaz spouští správce – vyžaduje oprávnění správy clusteru.

**Interpretace:**

- `{ _id: 1 }` (rozsahový): maximální kardinalita 85 952 a jedinečnost, ale klíč je **monotónní** – spoje se
  importovaly seřazené podle `_id`, takže nové zápisy by vždy mířily do posledního chunku na jednom shardu.
- `{ route_id: "hashed" }`: nemonotónní, ale jen 871 hodnot a nejčastější hodnota (linka L22) má 1 276 spojů.
  Všechny spoje jedné linky by ležely v jednom chunku, který nejde rozdělit (riziko „jumbo“ chunku) a
  granularita rozložení je omezená počtem linek.
- `{ route_id: "hashed", _id: 1 }` (zvolený): kardinalita 85 952, četnost nejčastější hodnoty 1, nemonotónní.
  Hashovaný prefix rozprostře linky rovnoměrně, `_id` umožní dělit i velkou linku a dotaz s `route_id` zůstává
  cílený na jeden shard (dotaz 14).

### Dotaz 13

**Zadání:** Navazuje na dotaz 12. Jak jsou data shardovaných kolekcí skutečně rozložena na shardy při zvoleném shard key? Pro trips a stops počet vlastněných dokumentů, velikost, podíl na celku, osiřelé dokumenty (po migraci chunku) a počet chunků na každém shardu. ($shardedDataDistribution vyžaduje roli správy clusteru, proto uživatel admin.)

**Uživatel:** `admin` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 13`

```javascript
const cfg = db.getSiblingDB("config");
const chunky = ns => {
  const c = cfg.collections.findOne({ _id: ns });
  return Object.fromEntries(cfg.chunks.aggregate([
    { $match: { uuid: c.uuid } },
    { $group: { _id: "$shard", n: { $sum: 1 } } },
    { $sort: { _id: 1 } }
  ]).toArray().map(x => [x._id, x.n]));
};
db.getSiblingDB("admin").aggregate([
  { $shardedDataDistribution: {} },
  { $match: { ns: { $in: ["pid.trips", "pid.stops"] } } },
  { $unwind: "$shards" },
  { $group: {
      _id: "$ns",
      celkem: { $sum: "$shards.numOwnedDocuments" },
      shardy: { $push: {
          shard: "$shards.shardName",
          dokumentu: "$shards.numOwnedDocuments",
          velikost_MB: { $round: [{ $divide: ["$shards.ownedSizeBytes", 1048576] }, 1] },
          osirelych: "$shards.numOrphanedDocs"
      } }
  } },
  { $project: {
      _id: 0,
      kolekce: "$_id",
      celkem: 1,
      shardy: { $map: {
          input: { $sortArray: { input: "$shardy", sortBy: { shard: 1 } } },
          as: "s",
          in: { $mergeObjects: ["$$s", { podil_pct: { $round: [
                  { $multiply: [{ $divide: ["$$s.dokumentu", "$celkem"] }, 100] }, 1] } }] }
      } }
  } },
  { $sort: { kolekce: 1 } }
]).toArray().map(d => ({ ...d, chunky_na_shardech: chunky(d.kolekce) }))
```

**Výstup:**

```
[
  {
    celkem: 19941,
    kolekce: 'pid.stops',
    shardy: [
      {
        shard: 'shard1rs',
        dokumentu: 6666,
        velikost_MB: 1.7,
        osirelych: 0,
        podil_pct: 33.4
      },
      {
        shard: 'shard2rs',
        dokumentu: 6723,
        velikost_MB: 1.8,
        osirelych: 0,
        podil_pct: 33.7
      },
      {
        shard: 'shard3rs',
        dokumentu: 6552,
        velikost_MB: 1.7,
        osirelych: 0,
        podil_pct: 32.9
      }
    ],
    chunky_na_shardech: { shard1rs: 1, shard2rs: 1, shard3rs: 1 }
  },
  {
    celkem: 85952,
    kolekce: 'pid.trips',
    shardy: [
      {
        shard: 'shard1rs',
        dokumentu: 28536,
        velikost_MB: 114.8,
        osirelych: 0,
        podil_pct: 33.2
      },
      {
        shard: 'shard2rs',
        dokumentu: 29942,
        velikost_MB: 109.1,
        osirelych: 0,
        podil_pct: 34.8
      },
      {
        shard: 'shard3rs',
        dokumentu: 27474,
        velikost_MB: 99.6,
        osirelych: 0,
        podil_pct: 32
      }
    ],
    chunky_na_shardech: { shard1rs: 1, shard2rs: 1, shard3rs: 1 }
  }
]
```

**Vysvětlení:** Navazuje na dotaz 12. Agregační fáze `$shardedDataDistribution` (spouští se nad databází `admin`) vrací pro
každou shardovanou kolekci a každý shard počet vlastněných dokumentů (`numOwnedDocuments`), jejich velikost
(`ownedSizeBytes`) a počet osiřelých dokumentů (`numOrphanedDocs` – kopie, které po migraci chunku čekají na
smazání). `$match` vybere kolekce databáze `pid`, `$unwind` a `$group` spočítají celkový počet, `$project` s `$map`
a `$mergeObjects` doplní každému shardu podíl na celku. Počty chunků se doplní pomocnou funkcí z metadat
config serverů (`config.chunks`, spojení přes `uuid` kolekce).

**Interpretace:** Spoje i zastávky jsou rozložené rovnoměrně – každý shard vlastní přibližně třetinu dokumentů
(viz podíly ve výstupu). To je přímý důsledek hashovaného prefixu shard key: hash rozprostře hodnoty `route_id`
(u zastávek `_id`) náhodně po celém rozsahu, takže každý ze tří počátečních rozsahů dostane podobný objem dat.
Podíly spojů se liší o necelé 3 procentní body (32,0–34,8 %), protože celá linka leží v jednom úseku hashů
a linky mají různý počet spojů (až 1 276); u zastávek s jedinečným klíčem je rozdíl jen 0,8 bodu.
Každý shard má u obou kolekcí jeden chunk – tři počáteční rozsahy hashů, které MongoDB vytvořilo při shardování
prázdné kolekce. Rozdíl objemu dat mezi shardy (99,6–114,8 MB u `trips`) je menší než práh balanceru
(trojnásobek velikosti chunku, 24 MB), takže balancer data dál nepřesouvá. Krátce po importu (výstup `check.sh`
z prvního spuštění) byly u `trips` na shard3rs 3 chunky a na shard1rs 4 042 osiřelých dokumentů: balancer tehdy
přesunul část rozsahu ze shard1rs na shard3rs, osiřelé kopie po zhruba 15 minutách smazal proces range deleter
(nyní 0) a od verze 7.0 automaticky běžící automerger sloučil sousední chunky na stejném shardu zpět do jednoho.
Mongos osiřelé dokumenty při čtení nevrací, dotazy přes mongos vidí jen vlastněné dokumenty. Kolekce `routes` ve výstupu není,
protože není shardovaná – celá leží na primárním shardu databáze (shard2rs).

### Dotaz 14

**Zadání:** Jak shard key ovlivňuje směrování dotazů? Plány dvou dotazů na spoje: podle linky (obsahuje shard key route_id -> cílený dotaz na jeden shard) a podle cílové stanice (bez shard key -> dotaz na všechny shardy). Pro každý dotaz typ plánu, oslovené shardy, počet vrácených a prohlédnutých dokumentů a čas.

**Uživatel:** `pid_reader` · spuštění: `docker compose exec mongos sh /scripts/run-queries.sh 14`

```javascript
const plany = [
  ["se shard key (route_id = L22)", db.trips.find({ route_id: "L22" }).explain("executionStats")],
  ["bez shard key (headsign = Bílá Hora)", db.trips.find({ headsign: "Bílá Hora" }).explain("executionStats")]
];
plany.map(([nazev, e]) => ({
  dotaz: nazev,
  typ_planu: e.queryPlanner.winningPlan.stage,
  shardy: e.queryPlanner.winningPlan.shards.map(s => s.shardName),
  vraceno: e.executionStats.nReturned,
  prohledano_dokumentu: e.executionStats.totalDocsExamined,
  prohledano_klicu_indexu: e.executionStats.totalKeysExamined,
  cas_ms: e.executionStats.executionTimeMillis
}))
```

**Výstup:**

```
[
  {
    dotaz: 'se shard key (route_id = L22)',
    typ_planu: 'SINGLE_SHARD',
    shardy: [ 'shard1rs' ],
    vraceno: 1276,
    prohledano_dokumentu: 1276,
    prohledano_klicu_indexu: 1276,
    cas_ms: 3
  },
  {
    dotaz: 'bez shard key (headsign = Bílá Hora)',
    typ_planu: 'SHARD_MERGE',
    shardy: [ 'shard3rs', 'shard1rs', 'shard2rs' ],
    vraceno: 758,
    prohledano_dokumentu: 85952,
    prohledano_klicu_indexu: 0,
    cas_ms: 140
  }
]
```

**Vysvětlení:** `explain("executionStats")` dotaz skutečně provede a vrátí plán i statistiky. U shardovaného clusteru
`queryPlanner.winningPlan.stage` ukazuje, jak mongos dotaz směroval: `SINGLE_SHARD` – podmínka obsahuje
prefix shard key (`route_id`), mongos z hashe hodnoty určí jediný chunk a shard; `SHARD_MERGE` – podmínka
shard key neobsahuje, dotaz jde na všechny shardy a mongos výsledky slučuje (scatter-gather). Statistiky
`totalKeysExamined` a `totalDocsExamined` ukazují, zda se použil index (IXSCAN nad indexem shard key) nebo
procházení kolekce (COLLSCAN, pole `headsign` index nemá).

**Interpretace:** Dotaz na linku L22 oslovil jen shard1rs, prošel přesně 1 276 klíčů indexu a 1 276 dokumentů a trval 3 ms.
Dotaz podle cílové stanice oslovil všechny tři shardy, prošel všech 85 952 dokumentů a trval 140 ms – asi 47×
déle, přestože vrátil méně dokumentů. To potvrzuje volbu shard key podle linky: nejčastější dotazy (podle linky)
jsou cílené a škálují s počtem shardů. Pro častý dotaz podle `headsign` by bylo vhodné vytvořit sekundární index,
který by odstranil procházení kolekce, ale dotaz by stále šel na všechny shardy.

### Dotaz 15

**Zadání:** Co se stane při výpadku primárního uzlu shardu shard2rs? Shard2rs je zároveň primární shard
databáze `pid`, takže na něm leží i neshardovaná kolekce `routes` a nová kolekce `failover_log`. Sleduje se stav
sady, čtení přes mongos a zápis s writeConcern majority před výpadkem, během něj a po obnovení uzlu.

**Příkazy v pořadí spuštění (na hostiteli):**

```powershell
# 1) stav před výpadkem
docker compose exec mongos sh /scripts/rs-stav.sh shard2rs
docker compose exec mongos sh /scripts/failover-dotaz.sh
# 2) výpadek primárního uzlu
docker compose stop shard2-a
# 3) během výpadku
docker compose exec mongos sh /scripts/rs-stav.sh shard2rs
docker compose exec mongos sh /scripts/failover-dotaz.sh
# 4) obnovení uzlu
docker compose start shard2-a
# 5) po obnovení
docker compose exec mongos sh /scripts/rs-stav.sh shard2rs
docker compose exec mongos sh /scripts/failover-dotaz.sh
```

Skript `rs-stav.sh` vypíše `rs.status()` sady (stav, zdraví, prioritu členů, čas zvolení primárního uzlu a `term`,
pořadové číslo volby). Skript `failover-dotaz.sh` jako uživatel `pid_app` přečte počet spojů (dotaz na všechny
shardy), počet linek (kolekce na shard2rs) a zapíše dokument do pomocné kolekce `failover_log` s
`writeConcern: { w: "majority" }`. Časy ve výpisu jsou v UTC (čas kontejneru).

**Výstup – před výpadkem:**

```
[17:05:29] stav replikační sady shard2rs
  shard2-a:27017   PRIMARY                    health=1  priorita=2  primární od 2026-12-28T14:30:57.000Z
  shard2-b:27017   SECONDARY                  health=1  priorita=1
  shard2-c:27017   SECONDARY                  health=1  priorita=1
  term (číslo volby): 1
[17:05:46] čtení a zápis přes mongos
  čtení trips (všechny shardy):     85952  (128 ms)
  čtení routes (primární shard):    871  (4 ms)
  zápis failover_log (w:majority):  true  (43 ms)
  záznamů ve failover_log celkem:   1
```

**Výstup – během výpadku (`docker compose stop shard2-a`):**

```
[17:11:13] stav replikační sady shard2rs
  shard2-a:27017   (not reachable/healthy)    health=0  priorita=2
  shard2-b:27017   PRIMARY                    health=1  priorita=1  primární od 2026-12-28T17:07:26.000Z
  shard2-c:27017   SECONDARY                  health=1  priorita=1
  term (číslo volby): 2
[17:11:22] čtení a zápis přes mongos
  čtení trips (všechny shardy):     85952  (106 ms)
  čtení routes (primární shard):    871  (6 ms)
  zápis failover_log (w:majority):  true  (11 ms)
  záznamů ve failover_log celkem:   2
```

**Výstup – po obnovení (`docker compose start shard2-a`):**

```
[17:12:39] stav replikační sady shard2rs
  shard2-a:27017   PRIMARY                    health=1  priorita=2  primární od 2026-12-28T17:11:47.000Z
  shard2-b:27017   SECONDARY                  health=1  priorita=1
  shard2-c:27017   SECONDARY                  health=1  priorita=1
  term (číslo volby): 3
[17:12:48] čtení a zápis přes mongos
  čtení trips (všechny shardy):     85952  (124 ms)
  čtení routes (primární shard):    871  (7 ms)
  zápis failover_log (w:majority):  true  (12 ms)
  záznamů ve failover_log celkem:   3
```

**Vysvětlení:** Členové replikační sady si každé 2 s posílají heartbeat. Když primární uzel neodpovídá déle než
`electionTimeoutMillis` (výchozí 10 s), sekundární uzel vyhlásí volbu; zvolen je ten, který získá hlasy většiny
členů (2 ze 3) a má nejaktuálnější oplog. Každá volba zvýší `term`. Mongos se o novém primárním uzlu dozví
ze sledování topologie a ovladač zápis automaticky zopakuje (retryable writes). Po návratu shard2-a dožene
replikaci z oplogu a protože má vyšší prioritu (2) než ostatní členové (1), vyvolá novou volbu
(priority takeover) a roli PRIMARY převezme zpět (`term` 3).

**Interpretace:** Výpadek jednoho uzlu ze tří neměl na data ani dostupnost vliv: nový primární uzel (shard2-b)
byl zvolen automaticky bez ručního zásahu (17:07:26 UTC), čtení i zápisy s `w: majority` dál procházely (2 ze 3 členů stále
tvoří většinu) a žádný ze tří zápisů se neztratil. První zápis trval 43 ms, protože zakládal kolekci
`failover_log`; další zápisy 11–12 ms. Při výpadku **dvou** uzlů téhož shardu by zbývající uzel nezískal většinu
hlasů, zůstal by SECONDARY a shard by byl jen pro čtení (s `readPreference` povolujícím sekundární uzly);
zápisy s `w: majority` by čekaly až do vypršení `wtimeout`. Při výpadku celého shardu by dotazy na jeho data
selhaly, dotazy cílené na ostatní shardy by fungovaly dál. Řešením je více členů sady (5 snese výpadek 2),
rozmístění členů do různých datových center a monitoring s upozorněním na stav sady.

## Závěr

Práce ukazuje plně automatizované nasazení shardovaného clusteru MongoDB 9.0 v minimální doporučené topologii
(3 shardy × 3 členové, 3 config servery, mongos) se zapnutou autentizací, autorizací a validací schématu.
Cluster se spustí jedním příkazem, inicializace je idempotentní (ověřeno opakovaným spuštěním) a data jsou
rozložena rovnoměrně na všechny tři shardy. Nad reálnými jízdními řády PID vzniklo 15 navazujících dotazů, které
odpovídají na otázky plánování dopravy: o svátku jede víkendový provoz (53 % pracovního dne), nejvytíženějšími
uzly jsou přestupní terminály na rozhraní města a regionu (Želivského, Kobylisy, Smíchovské nádraží), tramvaje
jezdí průměrně 19 km/h a linka 22 ve špičce každé 4 minuty. Dotazy nad clusterem doložily, že zvolený shard key
je nemonotónní s vysokou kardinalitou, že cílené dotazy podle linky jsou asi 47× rychlejší než dotazy na všechny
shardy, že výpadek primárního uzlu cluster zvládne bez ztráty dat a že `w: majority` stojí zhruba dvojnásobek
latence zápisu.

**Kritické zhodnocení:**

- Shardování na jednom počítači neprokazuje výkonový přínos – všechny shardy sdílejí stejný procesor a disk.
  Měření latence (PACELC) je ze stejného důvodu optimistické; v distribuovaném nasazení by rozdíl byl větší.
- Rozdíl mezi počtem spojů na shardech (27,5–29,9 tisíce) je dán tím, že celá linka leží v jednom úseku hashů;
  při malém počtu velkých linek může rozložení zůstat mírně nerovnoměrné.
- Analytické dotazy pracují s jedním referenčním dnem; data za 14 dní neumožňují dlouhodobé trendy ani
  porovnání jízdních řádů v čase.
- Výsledky bezbariérovosti zastávek jsou omezené kvalitou dat (u 65 % zastávek chybí informace).
- `readWriteDistribution` z `analyzeShardKey` nebylo vyhodnoceno, protože vyžaduje vzorkování skutečného provozu.

**Možná rozšíření:** napojení na GTFS Realtime (zpoždění, polohy vozidel) a srovnání plánu se skutečností;
`readConcern: "majority"` a měření jeho dopadu; demonstrace `reshardCollection` nebo `moveCollection` (přesun
`routes` na jiný shard); časové řady jízdních řádů za delší období; nasazení na více strojích s TLS a monitoringem.

## Prohlášení o použití AI

Při práci byl použit nástroj **Claude (Anthropic, model Claude Opus 5.5)** v rozhraní claude.ai, a to pro:

- návrh architektury clusteru, volbu shard key a struktury dat,
- návrhy skriptů pro přípravu dat (`data/priprava_dat.py`), `docker-compose.yml`, inicializačních,
  kontrolních a pomocných skriptů a validačních schémat,
- návrh 15 dotazů, notebooku s analýzou dat, schématu architektury a textu dokumentace.

Veškerý výstup jsem spouštěl na vlastním počítači (Windows 11, Docker Desktop), ověřoval a podle výsledků
upravoval. Co bylo nutné opravit:

- port 8080 pro Compass Web byl na mém počítači obsazený jiným programem – výchozí hodnota `COMPASS_PORT`
  v `.env.example` změněna na 18080 (port 8080 bývá obsazený často),
- kontrolní skript vypisoval `state=undefined`, protože MongoDB 9.0 už ve výpisu shardů pole `state` nevrací;
  doplněny počty dokumentů na jednotlivých uzlech, které zadání vyžaduje,
- dotaz 11 řadil pásma 12 a 13 chybně a hraniční uzly počítal jen z jednoho nástupiště,
- skript dotazů vypisoval zápornou dobu běhu kvůli korekci hodin virtuálního stroje Dockeru,
- v první verzi dotazů chyběl povinný dotaz s `$shardedDataDistribution` (doplněn jako dotaz 13),
- v grafu notebooku byla chybně zařazena pásma s více hodnotami,
- `init-replset.js` po restartu s existujícími daty občas volal `rs.initiate()` na už inicializovanou sadu
  (souběh: mongod přijímal spojení dřív, než z disku načetl konfiguraci replikační sady) – chybu jsem zjistil
  při opakovaném spuštění; opraveno čekáním na načtení konfigurace a ošetřením odpovědi `AlreadyInitialized`,
- primární shard databáze `pid` volil MongoDB automaticky, takže se při čistém startu lišil od dokumentace
  (shard1rs místo shard2rs) – v `init-cluster.js` doplněno pevné nastavení `primaryShard: "shard2rs"`
  před vytvořením kolekcí.

Výstupy z konzole v dokumentaci pocházejí ze skutečného běhu řešení. Za správnost odevzdaného řešení odpovídám já.

## Zdroje

- Anthropic. *Claude* [nástroj AI]. https://claude.ai
- Docker. *Docker Compose – Control startup and shutdown order*. https://docs.docker.com/compose/how-tos/startup-order/
- Docker. *Docker Desktop* [nástroj pro běh kontejnerů]. https://www.docker.com/products/docker-desktop/
- Docker Hub. *haohanyang/compass-web*. https://hub.docker.com/r/haohanyang/compass-web
- Docker Hub. *mongo – Official Image*. https://hub.docker.com/_/mongo
- Git. *Git* [systém pro správu verzí]. https://git-scm.com
- GitHub. *GitHub* [hosting repozitáře]. https://github.com
- Google. *GTFS Schedule Reference*. https://gtfs.org/documentation/schedule/reference/
- Graphviz. *Graphviz – Graph Visualization Software* [nástroj pro schéma architektury]. https://graphviz.org
- JetBrains. *IntelliJ IDEA* [vývojové prostředí, správa repozitáře]. https://www.jetbrains.com/idea/
- Matplotlib. *Matplotlib documentation*. https://matplotlib.org/stable/
- Microsoft. *Visual Studio Code* [editor]. https://code.visualstudio.com
- MongoDB. *analyzeShardKey (database command)*. https://www.mongodb.com/docs/manual/reference/command/analyzeShardKey/
- MongoDB. *Deploy a Self-Managed Sharded Cluster with Keyfile Authentication*. https://www.mongodb.com/docs/manual/tutorial/deploy-sharded-cluster-with-keyfile-access-control/
- MongoDB. *Hashed Sharding*. https://www.mongodb.com/docs/manual/core/hashed-sharding/
- MongoDB. *Localhost Exception*. https://www.mongodb.com/docs/manual/core/localhost-exception/
- MongoDB. *Release Notes for MongoDB 9.0*. https://www.mongodb.com/docs/manual/release-notes/9.0/
- MongoDB. *Replica Set Elections*. https://www.mongodb.com/docs/manual/core/replica-set-elections/
- MongoDB. *Schema Validation*. https://www.mongodb.com/docs/manual/core/schema-validation/
- MongoDB. *$shardedDataDistribution (aggregation stage)*. https://www.mongodb.com/docs/manual/reference/operator/aggregation/shardedDataDistribution/
- MongoDB. *WiredTiger Storage Engine*. https://www.mongodb.com/docs/manual/core/wiredtiger/
- MongoDB. *Write Concern*. https://www.mongodb.com/docs/manual/reference/write-concern/
- NumPy. *NumPy documentation*. https://numpy.org/doc/
- pandas. *pandas documentation*. https://pandas.pydata.org/docs/
- PID. *Jízdní řády PID ve formátu GTFS* (PID_GTFS.zip, staženo 17. 11. 2026). https://data.pid.cz/PID_GTFS.zip
- PID. *Otevřená data PID* (licence CC BY 4.0, ROPID). https://pid.cz/o-systemu/opendata/
- Project Jupyter. *Jupyter Notebook*. https://jupyter.org
- Přednášky předmětu: *Data, databáze, NoSQL a Big Data*; *MongoDB*; *Semestrální projekt – prezentace zadání 2026*.
- Python Software Foundation. *Python* [jazyk pro přípravu a analýzu dat]. https://www.python.org
