// Inicializace shardovaného clusteru přes směrovač mongos.
// Běží v síťovém jmenném prostoru služby mongos (network_mode: service:mongos), takže pro
// prvního uživatele clusteru platí výjimka localhost na mongos.
//
// Pořadí: správce -> výchozí write/read concern -> shardy -> uživatelé -> primární shard databáze
//         -> kolekce s validací -> sharding kolekcí -> velikost chunků -> indexy
// Každý krok nejdřív ověří aktuální stav a provede se jen tehdy, pokud ještě proveden nebyl.

load("/scripts/schemas.js");

const ROOT_USER = process.env.MONGO_ROOT_USER;
const ROOT_PASSWORD = process.env.MONGO_ROOT_PASSWORD;
const DB_NAME = "pid";
// Primární shard databáze pid: leží na něm neshardovaná kolekce routes. MongoDB by ho jinak zvolil
// automaticky při vytvoření databáze (shard s nejmenším objemem dat), takže by se mezi čistými
// starty lišil; pevná volba zajistí, že architektura odpovídá dokumentaci při každém spuštění.
const PRIMARY_SHARD = "shard2rs";

const SHARDS = {
  shard1rs: "shard1rs/shard1-a:27017,shard1-b:27017,shard1-c:27017",
  shard2rs: "shard2rs/shard2-a:27017,shard2-b:27017,shard2-c:27017",
  shard3rs: "shard3rs/shard3-a:27017,shard3-b:27017,shard3-c:27017",
};

// Sharding kolekcí a velikost chunku v MB (zdůvodnění v README, kapitola Sharding)
const SHARDED = {
  // spoje: hashovaný route_id rozprostře linky rovnoměrně mezi shardy a dotazy na jednu linku
  // směruje na jeden shard; _id doplňuje kardinalitu, takže i velká linka jde rozdělit (žádný jumbo chunk)
  trips: { key: { route_id: "hashed", _id: 1 }, chunkSizeMB: 8 },
  // zastávky: hashovaný _id (stop_id) = rovnoměrné rozložení, dotazy jsou hlavně geografické
  stops: { key: { _id: "hashed" }, chunkSizeMB: 1 },
  // linky (871 dokumentů) zůstávají neshardované na primárním shardu databáze, viz README
};

const INDEXES = {
  stops: [
    { key: { location: "2dsphere" }, options: { name: "location_2dsphere" } },
    { key: { zones: 1 }, options: { name: "zones_1" } },
  ],
  routes: [
    { key: { route_type: 1, short_name: 1 }, options: { name: "route_type_1_short_name_1" } },
  ],
  trips: [
    { key: { "stop_times.stop_id": 1 }, options: { name: "stop_times.stop_id_1" } },
  ],
};

const log = (msg) => print(`[cluster-init] ${msg}`);
const admin = db.getSiblingDB("admin");
const config = db.getSiblingDB("config");
const pid = db.getSiblingDB(DB_NAME);

// ---------- 1) správce clusteru ----------
try {
  admin.auth(ROOT_USER, ROOT_PASSWORD);
  log("správce clusteru existuje, přihlášeno");
} catch (e) {
  log("správce clusteru neexistuje, vytvářím přes výjimku localhost");
  admin.createUser({ user: ROOT_USER, pwd: ROOT_PASSWORD, roles: [{ role: "root", db: "admin" }] });
  admin.auth(ROOT_USER, ROOT_PASSWORD);
}

// ---------- 2) výchozí write a read concern clusteru (nastavení je idempotentní) ----------
// w: majority = zápis potvrdí většina členů shardu (2 ze 3), j: true = až po zápisu do žurnálu
admin.runCommand({
  setDefaultRWConcern: 1,
  defaultWriteConcern: { w: "majority", j: true },
  defaultReadConcern: { level: "local" },
});
log("výchozí writeConcern { w: 'majority', j: true }, readConcern 'local'");

// ---------- 3) přidání shardů ----------
const existingShards = admin.runCommand({ listShards: 1 }).shards.map((s) => s._id);
for (const [name, connection] of Object.entries(SHARDS)) {
  if (existingShards.includes(name)) {
    log(`shard ${name} už je součástí clusteru`);
  } else {
    sh.addShard(connection);
    log(`přidán shard ${name}`);
  }
}

// ---------- 4) uživatelé databáze pid (princip nejmenších oprávnění) ----------
// updateUser při opakovaném spuštění srovná heslo a role se souborem .env
function ensureUser(user, pwd, roles) {
  if (admin.getUser(user) === null) {
    admin.createUser({ user, pwd, roles });
    log(`vytvořen uživatel ${user}`);
  } else {
    admin.updateUser(user, { pwd, roles });
    log(`uživatel ${user} existuje, heslo a role aktualizovány`);
  }
}
ensureUser(process.env.MONGO_APP_USER, process.env.MONGO_APP_PASSWORD,
           [{ role: "readWrite", db: DB_NAME }]);
ensureUser(process.env.MONGO_READER_USER, process.env.MONGO_READER_PASSWORD,
           [{ role: "read", db: DB_NAME }]);

// ---------- 5) primární shard databáze pid (před vytvořením kolekcí) ----------
// Databáze se založí bez kolekcí a případně se přesune na PRIMARY_SHARD, dokud je prázdná –
// movePrimary tak nepřesouvá žádná data. Při opakovaném spuštění je primární shard už správný a nic se neděje.
function runAdmin(cmd) {
  // mongosh může chybu příkazu vrátit jako { ok: 0 } nebo vyhodit výjimku – sjednotíme na výjimku
  const res = admin.runCommand(cmd);
  if (res.ok !== 1) throw new Error(`${JSON.stringify(cmd)}: ${res.errmsg || JSON.stringify(res)}`);
  return res;
}
let dbInfo = config.databases.findOne({ _id: DB_NAME });
if (dbInfo === null) {
  try {
    // novější verze umí primární shard zvolit rovnou při založení databáze
    runAdmin({ enableSharding: DB_NAME, primaryShard: PRIMARY_SHARD });
  } catch (e) {
    runAdmin({ enableSharding: DB_NAME });
  }
  dbInfo = config.databases.findOne({ _id: DB_NAME });
  log(`databáze ${DB_NAME} založena, primární shard ${dbInfo.primary}`);
}
if (dbInfo.primary === PRIMARY_SHARD) {
  log(`primární shard databáze ${DB_NAME} je ${PRIMARY_SHARD}`);
} else {
  runAdmin({ movePrimary: DB_NAME, to: PRIMARY_SHARD });
  log(`primární shard databáze ${DB_NAME} přesunut z ${dbInfo.primary} na ${PRIMARY_SHARD}`);
}

// ---------- 6) kolekce s povinnou validací $jsonSchema ----------
const existingCollections = pid.getCollectionNames();
for (const [name, schema] of Object.entries(PID_SCHEMAS)) {
  const validation = {
    validator: { $jsonSchema: schema },
    validationLevel: "strict", // kontrolují se všechny vkládané i měněné dokumenty
    validationAction: "error", // nevyhovující dokument databáze odmítne
  };
  if (existingCollections.includes(name)) {
    // kolekce existuje: srovnat pravidla s aktuální verzí schématu (collMod je idempotentní)
    pid.runCommand({ collMod: name, ...validation });
    log(`kolekce ${name} existuje, validace aktualizována`);
  } else {
    pid.createCollection(name, validation);
    log(`vytvořena kolekce ${name} s validací $jsonSchema`);
  }
}

// ---------- 7) sharding kolekcí a velikost chunku ----------
function isSharded(ns) {
  // od MongoDB 8.0 jsou v config.collections i neshardované "sledované" kolekce (unsplittable)
  const c = config.collections.findOne({ _id: ns });
  return c !== null && c.unsplittable !== true;
}
for (const [name, def] of Object.entries(SHARDED)) {
  const ns = `${DB_NAME}.${name}`;
  if (isSharded(ns)) {
    log(`kolekce ${ns} už je shardovaná`);
  } else {
    sh.shardCollection(ns, def.key);
    log(`kolekce ${ns} shardována podle ${JSON.stringify(def.key)}`);
  }
  // výchozí velikost chunku je 128 MB; při menším objemu dat by se distribuce neprojevila
  admin.runCommand({ configureCollectionBalancing: ns, chunkSize: def.chunkSizeMB });
  log(`kolekce ${ns}: velikost chunku ${def.chunkSizeMB} MB`);
}

// ---------- 8) sekundární indexy (createIndex je idempotentní) ----------
for (const [name, list] of Object.entries(INDEXES)) {
  for (const idx of list) {
    pid.getCollection(name).createIndex(idx.key, idx.options);
    log(`index ${name}.${idx.options.name}`);
  }
}

log("hotovo");
