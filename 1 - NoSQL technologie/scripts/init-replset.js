// Inicializace jedné replikační sady (config servery nebo shard).
// Spouští se z kontejneru, který sdílí síť s prvním členem sady (network_mode: service:...),
// takže spojení na 127.0.0.1:27017 je pro mongod spojením z localhost a platí výjimka localhost:
// dokud v sadě neexistuje žádný uživatel, smí lokální spojení sadu inicializovat a vytvořit
// prvního uživatele. Z jiného kontejneru by šlo o vzdálené spojení a příkazy by byly odmítnuty.
//
// Idempotence: sada se inicializuje jen tehdy, pokud ještě inicializovaná není (hello().setName),
// uživatel se vytváří jen tehdy, pokud se pod ním nelze přihlásit.

const RS_NAME = process.env.RS_NAME;
const RS_MEMBERS = process.env.RS_MEMBERS.split(",");
const IS_CONFIG = process.env.RS_CONFIGSVR === "true";
const ROOT_USER = process.env.MONGO_ROOT_USER;
const ROOT_PASSWORD = process.env.MONGO_ROOT_PASSWORD;
const TIMEOUT_MS = 180000;

const log = (msg) => print(`[${RS_NAME}] ${msg}`);
const admin = db.getSiblingDB("admin");

// Čekání na splnění podmínky (žádné pevné sleep, ale opakovaný dotaz na stav s časovým limitem)
function waitFor(condition, description) {
  const start = Date.now();
  while (true) {
    try {
      if (condition()) return;
    } catch (e) {
      // během volby primárního uzlu mohou příkazy krátce selhávat
    }
    if (Date.now() - start > TIMEOUT_MS) {
      throw new Error(`Vypršel čas při čekání na: ${description}`);
    }
    sleep(1000);
  }
}

// 1) Je už v sadě správce? Pokud se lze přihlásit, výjimka localhost už neplatí.
let authenticated = false;
try {
  admin.auth(ROOT_USER, ROOT_PASSWORD);
  authenticated = true;
  log("přihlášení správce proběhlo, sada už byla dříve inicializována");
} catch (e) {
  log("správce zatím neexistuje, použije se výjimka localhost");
}

// 2) Inicializace replikační sady. hello() je povolen i bez přihlášení.
if (db.hello().setName === RS_NAME) {
  log("replikační sada už je inicializovaná, přeskakuji rs.initiate()");
} else {
  const config = {
    _id: RS_NAME,
    // první člen má vyšší prioritu, aby se po startu stal primárním uzlem právě on
    // (na něm běží tento skript a přes výjimku localhost na něm vytvoří uživatele)
    members: RS_MEMBERS.map((host, i) => ({ _id: i, host: host, priority: i === 0 ? 2 : 1 })),
  };
  if (IS_CONFIG) config.configsvr = true;
  const res = rs.initiate(config);
  log(`rs.initiate(): ${JSON.stringify(res)}`);
}

// 3) Čekání na primární uzel sady
waitFor(() => db.hello().primary !== undefined, "zvolení primárního uzlu");
log(`primární uzel: ${db.hello().primary}`);

// 4) Lokální správce shardu. U config serverů se uživatel nevytváří zde:
//    uživatelé clusteru jsou uloženi právě na config serverech a vytvoří je cluster-init přes mongos.
if (!IS_CONFIG && !authenticated) {
  // uživatele lze zapsat jen na primárním uzlu a výjimka localhost platí jen pro tento uzel
  waitFor(() => db.hello().isWritablePrimary === true, "tento uzel je primární");
  admin.createUser({
    user: ROOT_USER,
    pwd: ROOT_PASSWORD,
    roles: [{ role: "root", db: "admin" }],
  });
  admin.auth(ROOT_USER, ROOT_PASSWORD);
  authenticated = true;
  log(`vytvořen lokální správce shardu '${ROOT_USER}'`);
}

// 5) Výpis stavu členů (jen pokud jsme přihlášeni; rs.status() vyžaduje oprávnění)
if (authenticated) {
  waitFor(
    () => rs.status().members.every((m) => [1, 2].includes(m.state)),
    "všichni členové ve stavu PRIMARY nebo SECONDARY"
  );
  rs.status().members.forEach((m) => log(`  ${m.name.padEnd(16)} ${m.stateStr}`));
}
log("hotovo");
