# HOWTO – nasazení 1. části (MongoDB)

## Požadavky

| Položka | Hodnota |
|---|---|
| Platforma | x86_64; otestováno na Windows 11 + Docker Desktop (backend WSL2) |
| Docker | Docker Engine s Docker Compose v2 (`docker compose`, Compose Specification bez atributu `version`) |
| Operační paměť | počítač s 16 GB RAM; Docker musí mít k dispozici aspoň 8 GB (výchozí stav Docker Desktop s WSL2 na 16GB počítači). Součet limitů kontejnerů je asi 7,9 GB, skutečná spotřeba po importu je nižší |
| Disk | asi 1,5 GB (obrazy asi 1 GB, data v 12 volumes několik set MB) |
| Volné porty na `127.0.0.1` | `MONGOS_PORT` (výchozí 27017) a `COMPASS_PORT` (výchozí 18080), lze změnit v `.env` |
| Síť | jen pro první stažení obrazů z Docker Hubu; data jsou v repozitáři |

ARM64 nebylo testováno (oficiální obraz `mongo` ARM64 podporuje, `haohanyang/compass-web` nebyl ověřen).

## Postup nasazení

```bash
git clone <adresa repozitáře>
cd "<repozitář>/1 - NoSQL technologie"
cp .env.example .env            # Windows PowerShell: Copy-Item .env.example .env
docker compose up -d
```

Nic dalšího není potřeba: `docker compose up -d` vygeneruje keyfile, spustí a inicializuje replikační sady,
vytvoří uživatele, kolekce s validací, nastaví sharding, indexy a naimportuje data. Příkaz skončí, až doběhne
import (jednorázové služby `cluster-init` a `data-import`).

Pokud je některý port obsazený (chyba `port is already allocated` nebo na Windows „Došlo k pokusu o přístup
k soketu způsobem zakázaným…“), změňte `MONGOS_PORT` nebo `COMPASS_PORT` v `.env` a spusťte `docker compose up -d`
znovu. Na Windows lze vyhrazené porty ověřit příkazem `netsh interface ipv4 show excludedportrange protocol=tcp`
a obsazené příkazem `netstat -ano | findstr :18080`.

## Orientační čas startu

| Spuštění | Čas |
|---|---|
| první spuštění včetně stažení obrazů (asi 1 GB) | 3–6 minut podle rychlosti připojení, z toho asi 1–2 minuty start a inicializace clusteru a asi 1–2 minuty import |
| opakované spuštění (`docker compose up -d` nad existujícími volumes) | asi 30–60 sekund (inicializace a import se přeskočí) |
| úplně od začátku bez stahování (`docker compose down -v && docker compose up -d`) | asi 2–4 minuty |

## Kontrolní seznam

1. **Stav služeb**

   ```bash
   docker compose ps -a
   ```

   Očekávaný výstup: 13 databázových služeb (`cfg1`–`cfg3`, `shard1-a` … `shard3-c`, `mongos`) ve stavu
   `Up … (healthy)`; jednorázové služby `mongo-keyfile`, `cfg-init`, `shard1-init`, `shard2-init`, `shard3-init`,
   `cluster-init`, `data-import` ve stavu `Exited (0)`; `compass-web` ve stavu `Up`.

2. **Stav clusteru a rozložení dat**

   ```bash
   docker compose exec mongos sh /scripts/check.sh
   ```

   Očekávaný výstup:
   - sekce 1: tři shardy `shard1rs`, `shard2rs`, `shard3rs`, balancer zapnutý,
   - sekce 2: v každé ze sad `cfgrs`, `shard1rs`, `shard2rs`, `shard3rs` jeden člen `PRIMARY`, dva `SECONDARY`,
     `health=1`, zpoždění 0–1 s,
   - sekce 3: `routes 871`, `stops 19941`, `trips 85952` dokumentů,
   - sekce 4: `pid.stops` a `pid.trips` mají dokumenty na všech třech shardech (každý zhruba třetinu),
   - sekce 6: na každém z 9 uzlů je nenulový počet dokumentů `trips` a `stops`, členové téže sady mají stejné počty,
   - sekce 7: primární shard databáze `pid`.

   Krátce po importu mohou být u `pid.trips` osiřelé dokumenty (po migraci chunku) – smažou se do 15 minut.

3. **Logy inicializace** (volitelně)

   ```bash
   docker compose logs cfg-init shard1-init cluster-init data-import
   ```

   Očekávaný výstup: hlášky `hotovo` u inicializačních skriptů a `[import] …: hotovo (… dokumentů)` u importu;
   při opakovaném spuštění `… už je inicializovaná`, `… už je shardovaná` a `[import] …: kompletní …, přeskakuji`.

4. **Idempotence**

   ```bash
   docker compose up -d
   docker compose ps -a
   docker compose exec mongos sh /scripts/check.sh
   ```

   Očekávaný výstup: jednorázové služby znovu `Exited (0)`, počty dokumentů beze změny.

5. **Přihlášení do webového rozhraní**

   Otevřete `http://localhost:18080` (nebo port podle `COMPASS_PORT`). Compass Web je připojený jako uživatel
   `pid_reader` (jen čtení) a zobrazí databázi `pid` s kolekcemi `routes`, `stops`, `trips`.

6. **Přihlášení z mongosh**

   ```bash
   docker compose exec mongos mongosh -u pid_reader -p --authenticationDatabase admin pid
   ```

   Heslo je `MONGO_READER_PASSWORD` z `.env`. Příkaz `db.trips.countDocuments({})` vrátí `85952`.

7. **Autorizace a validace**

   ```bash
   docker compose exec mongos sh /scripts/autorizace.sh
   ```

   Očekávaný výstup: čtení uživatelem `pid_reader` projde, jeho zápis skončí `not authorized`; zápis
   uživatelem `pid_app` projde, neplatný dokument skončí `Document failed validation`, čtení databáze `admin`
   a správa clusteru skončí `not authorized`; dotaz bez přihlášení skončí `requires authentication`.

## Dotazy a měření

```bash
docker compose exec mongos sh /scripts/run-queries.sh          # dotazy 1–14
docker compose exec mongos sh /scripts/run-queries.sh 4 7      # vybrané dotazy
docker compose cp mongos:/tmp/vystupy.txt ./vystupy.txt        # uložení výstupu do souboru (UTF-8)
docker compose exec mongos sh /scripts/pacelc.sh               # měření latence w:1 vs. w:majority
```

Dotaz 15 (simulace výpadku) se provádí ručně podle postupu na konci `queries.txt` a v README.

## Zastavení a úklid

```bash
docker compose stop            # zastaví kontejnery, data zůstanou
docker compose down            # smaže kontejnery a síť, volumes (data, keyfile) zůstanou
docker compose down -v         # smaže i volumes – další start začne od nuly
```

## Analýza dat (mimo Docker)

```bash
cd data
pip install -r requirements.txt
jupyter notebook analyza_dat.ipynb
```

Data pro import lze znovu vytvořit z původního souboru: `python priprava_dat.py PID_GTFS.zip .`
(výstup je deterministický, otisky jsou v `data/SHA256SUMS`).
