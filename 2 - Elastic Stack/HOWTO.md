# HOWTO – nasazení řešení (2. část)

## Postup nasazení

Linux / macOS (bash):

```
git clone https://github.com/JendaSova/nosql-semestralni-prace.git
cd "nosql-semestralni-prace/2 - Elastic Stack"
cp .env.example .env
docker compose up -d
```

Windows (PowerShell):

```
git clone https://github.com/JendaSova/nosql-semestralni-prace.git
cd "nosql-semestralni-prace\2 - Elastic Stack"
Copy-Item .env.example .env
docker compose up -d
```

Pokud běží 1. část práce (MongoDB), je vhodné ji předem zastavit (`docker compose stop` ve složce
`1 - NoSQL technologie`), aby měl Elastic Stack dost paměti.

Po spuštění:

- **Kibana:** http://localhost:5601 – uživatel `elastic`, heslo `ELASTIC_PASSWORD` ze souboru `.env`
  (výchozí `ZmenteHesloElastic2026`). Dashboard: menu ☰ → **Dashboards** → **FVE, počasí a ceny elektřiny**.
- **Elasticsearch API:** http://localhost:9200 (uživatel `elastic`).
- **Dotazy:** Kibana → ☰ → **Dev Tools** → vložit dotaz z `elk/queries/queries.txt`, nebo všechny najednou:

  ```
  docker compose run --rm --entrypoint bash setup /setup/run-queries.sh
  ```
- **Kontrola stavu clusteru a rozložení dat** (`_cluster/health`, `_cat/indices`, `_cat/shards`, `_cat/allocation`,
  `allocation/explain`, šablony):

  ```
  docker compose run --rm --entrypoint bash setup /setup/check.sh
  ```

  V PowerShellu ukládejte výstup do souboru přes `| Out-File -Encoding utf8 vystup.txt` (přesměrování `>` ukládá UTF-16).

Zastavení: `docker compose stop` (data zůstanou). Úplné odstranění včetně dat: `docker compose down -v`
– po dalším `up -d` se vše znovu nastaví a naimportuje.

## Požadavky

- Docker Engine s Docker Compose v2 (testováno s Docker Desktop na Windows 11 / WSL 2).
- Minimální operační paměť: **8 GB RAM** počítače, Dockeru přidělit alespoň **6 GB** (limity kontejnerů:
  Elasticsearch 2 GB, Logstash 1,5 GB, Kibana 1,5 GB).
- Disk: asi 4 GB pro obrazy a data.
- Přístup k `docker.elastic.co` při prvním spuštění (stažení obrazů).
- Volné porty 9200 a 5601 na `127.0.0.1` (lze změnit v `.env`: `ES_PORT`, `KIBANA_PORT`).
- Otestovaná platforma: **x86_64** (Windows 11, Docker Desktop). Obrazy Elastic jsou vícearchitekturní,
  řešení by mělo běžet i na ARM64, ale to nebylo testováno.
- Na Linuxu může Elasticsearch vyžadovat `vm.max_map_count ≥ 262144` (`sudo sysctl -w vm.max_map_count=262144`);
  Docker Desktop to nastavuje sám.

## Orientační čas nastartování

- **První spuštění (včetně stažení obrazů):** asi 2–3 minuty – stažení obrazů kolem 1 minuty (podle připojení),
  Elasticsearch healthy za ~30 s, Logstash a Kibana za dalších ~40 s, import všech 52 165 dokumentů do 1 minuty.
- **Opakované spuštění:** asi 1 minuta (Kibana je připravená nejpozději; data se znovu neimportují).

## Kontrolní seznam

| Kontrola | Příkaz | Očekávaný výstup |
|---|---|---|
| stav všech služeb | `docker compose ps -a` | `elasticsearch`, `logstash`, `kibana` ve stavu `Up … (healthy)`; `setup` a `dashboard-import` ve stavu `Exited (0)` |
| nastavení zabezpečení | `docker compose logs setup` | 4 řádky `[setup] OK: …` a `[setup] hotovo` |
| import dashboardu | `docker compose logs dashboard-import` | `[dashboard-import] OK: dashboard.ndjson – importováno objektů: 4` |
| stav clusteru Elasticsearch | `GET _cluster/health` (Dev Tools) nebo `check.sh` | `"status" : "yellow"`, `"number_of_nodes" : 1`, `"unassigned_primary_shards" : 0` – yellow je na jednom uzlu očekávaný (nepřiřazené repliky, viz README) |
| indexy a počty dokumentů | `GET _cat/indices/fve,pocasi,ceny?v` | `fve` 365, `pocasi` 8760, `ceny` 35040 dokumentů, každý `pri 1 rep 1`, `health yellow` |
| shardy | `GET _cat/shards/fve,pocasi,ceny?v` | 3 primární shardy `STARTED` na `es01`, 3 repliky `UNASSIGNED` (`INDEX_CREATED`) |
| šablony | `GET _index_template/ceny` | šablona `ceny`, `index_patterns: ["ceny"]`, `priority: 200` (stejně `fve`, `pocasi`) |
| Logstash načetl všechny soubory | `docker compose exec logstash ls /usr/share/logstash/data` | 6 souborů `sincedb_*` a 6 souborů `dokonceno_*.log` |
| dotazy | `docker compose run --rm --entrypoint bash setup /setup/run-queries.sh` | 6 výstupů shodných s `elk/queries/queries.txt` (např. dotaz 1: `"value" : 460`) |
| přihlášení do Kibany a dostupnost dashboardu | http://localhost:5601 → `elastic` → Dashboards | dashboard „FVE, počasí a ceny elektřiny“ s 8 panely, časový rozsah 1. 11. 2025 – 1. 11. 2026, metrika „Roční výroba FVE“ = 8,559.4 |

## Řešení problémů

| Příznak | Příčina a řešení |
|---|---|
| `setup` skončí chybou `401` | hesla v `.env` byla změněna po prvním spuštění; Elasticsearch si pamatuje původní heslo `elastic` ve volume → `docker compose down -v` a znovu `up -d` |
| Kibana zůstává `health: starting` | první start Kibany trvá 1–2 minuty (migrace systémových indexů); ověřte `docker compose logs kibana` |
| dashboard je prázdný | časový rozsah: dashboard má uložený rozsah 1. 11. 2025 – 1. 11. 2026; při ručně změněném rozsahu data mimo něj nejsou vidět |
| kontejner Elasticsearch se restartuje | málo paměti pro Docker, případně `vm.max_map_count` na Linuxu |
