# Semestrální práce – NoSQL databáze a Elastic Stack

Jméno a příjmení: Jan Sova

Kód studenta: I2500866

Studijní program: Aplikovaná Informatika

Předmět (název a zkratka): NoSQL Databáze KIKM/NOSQL

Akademický rok: 2026/2027

Zvolená NoSQL databáze (Redis / MongoDB / Apache Cassandra): MongoDB

Téma 1. části: Jízdní řády Pražské integrované dopravy (PID, formát GTFS) ve shardovaném clusteru MongoDB 9.0.4

Téma 2. části: Domácí fotovoltaika, počasí a spotové ceny elektřiny (1. 11. 2025 – 31. 10. 2026) v Elastic Stacku 9.6.0

## Repozitář a odevzdání

- **Git repozitář:** https://github.com/JendaSova/nosql-semestralni-prace (větev `main`)
- ZIP odevzdaný v kurzu obsahuje celý repozitář **kromě souboru `1 - NoSQL technologie/data/PID_GTFS.zip`**
  (44 MB, původní jízdní řády PID ve formátu GTFS), který se kvůli limitu 50 MB do odevzdávacího formuláře nevejde.
  Soubor je součástí repozitáře na GitHubu (kontrolní součet v `1 - NoSQL technologie/data/SHA256SUMS`).
  **Ke spuštění řešení není potřeba** – import dat používá připravené soubory `routes.jsonl.gz`, `stops.jsonl.gz`
  a `trips.jsonl.gz`; `PID_GTFS.zip` slouží jen jako vstup skriptu `data/priprava_dat.py`, kterým lze tyto soubory
  znovu vytvořit.

## Přehled řešení

| | 1. část – NoSQL technologie | 2. část – Elastic Stack |
|---|---|---|
| Technologie | MongoDB 9.0.4 (shardovaný cluster), Compass Web | Elasticsearch, Logstash, Kibana 9.6.0 |
| Architektura | 3 config servery, 3 shardy po 3 uzlech (replikační sady), 1 mongos – 13 databázových procesů | 1 uzel Elasticsearch, 6 pipeline Logstashe, Kibana |
| Data | GTFS jízdní řády PID (`PID_GTFS.zip`) → kolekce `routes`, `stops`, `trips` | SEMS+ (výroba FVE), Open-Meteo (počasí), OTE (ceny denního trhu) → indexy `fve`, `pocasi`, `ceny` (52 165 dokumentů) |
| Zabezpečení | keyfile mezi uzly, SCRAM-SHA-256, uživatelé `admin`, `pid_app` (zápis), `pid_reader` (čtení) | zapnuté zabezpečení, uživatelé `elastic`, `kibana_system`, `logstash_internal` (jen zápis do vlastních indexů) |
| Výstupy | 15 dotazů (`queries.txt`) s výstupy, kontrolní a demonstrační skripty | 5 dotazů Query DSL + 1 ES\|QL (`elk/queries/queries.txt`), dashboard s 8 vizualizacemi (Lens) |
| Adresy po spuštění | mongos `127.0.0.1:27017`, Compass Web `http://localhost:18080` | Kibana `http://localhost:5601`, Elasticsearch `http://localhost:9200` |

Podrobný popis je v souboru `README.md` každé části, postup nasazení a kontrolní seznam v `HOWTO.md`.

## Struktura repozitáře

| Cesta | Obsah | Hotovo |
|---|---|---|
| `1 - NoSQL technologie/data/` | datové soubory, Jupyter notebook s analýzou dat a `requirements.txt` | ☑ |
| `1 - NoSQL technologie/docker-compose.yml` | spuštění celého řešení 1. části jedním příkazem | ☑ |
| `1 - NoSQL technologie/.env.example` | vzor konfigurace a přihlašovacích údajů | ☑ |
| `1 - NoSQL technologie/HOWTO.md` | postup nasazení řešení | ☑ |
| `1 - NoSQL technologie/queries.txt` | 15 netriviálních dotazů do databáze (zároveň popsaných v `README.md`) | ☑ |
| `1 - NoSQL technologie/scripts/` | inicializační skripty a kontrolní skript (např. `check.sh`) | ☑ |
| `1 - NoSQL technologie/README.md` | popis řešení 1. části | ☑ |
| `2 - Elastic Stack/data/` | datové soubory, Jupyter notebook s analýzou dat a `requirements.txt` | ☑ |
| `2 - Elastic Stack/docker-compose.yml` | spuštění celého řešení 2. části jedním příkazem | ☑ |
| `2 - Elastic Stack/.env.example` | vzor konfigurace a přihlašovacích údajů | ☑ |
| `2 - Elastic Stack/elk/` | konfigurační a doplňkové soubory řešení Elastic Stack | ☑ |
| `2 - Elastic Stack/HOWTO.md` | postup nasazení řešení | ☑ |
| `2 - Elastic Stack/README.md` | popis řešení 2. části | ☑ |
| `2 - Elastic Stack/results/` | exportované saved objects (NDJSON) a obrázky vizualizací | ☑ |
| `2 - Elastic Stack/results/HOWTO.md` | popis tvorby vizualizací | ☑ |
| `2 - Elastic Stack/results/README.md` | popis jednotlivých vizualizací a jejich výsledků | ☑ |
| `.gitignore` | obsahuje například `.env` | ☑ |

## Spuštění

Každá část se spouští samostatně ze své složky:

```
cd "1 - NoSQL technologie"
cp .env.example .env
docker compose up -d
```

Ve Windows PowerShell vytvořte `.env` příkazem `Copy-Item .env.example .env`. Postup pro 2. část je stejný ve složce
`2 - Elastic Stack`. Podrobný postup je v souboru `HOWTO.md` každé části.

Obě části jsou paměťově náročné (1. část 13 databázových kontejnerů a Compass Web, 2. část asi 5 GB pro kontejnery), proto je vhodné je
spouštět postupně a nepotřebnou část zastavit příkazem `docker compose stop`. Obě části mají vlastní síť a vlastní
volumes, takže se navzájem neovlivňují.

Obě části byly před odevzdáním ověřeny čistým spuštěním (`docker compose down -v` a `docker compose up -d`)
na Windows 11 s Docker Desktop.

## Pravidla práce s repozitářem

- Soubor `.env` do repozitáře nepatří, odevzdává se pouze `.env.example` se zkušebními hodnotami.
- Jednotlivý soubor nesmí přesáhnout 100 MB.
- Skripty spouštěné v kontejnerech (`*.sh`) musí mít konce řádků LF, jinak se v Linuxu nespustí. Nastavení je v souboru `.gitattributes`.
- Před odevzdáním ověřte v obou částech čisté spuštění příkazem `docker compose down -v && docker compose up -d`.

## Použití nástrojů umělé inteligence

V obou částech byl použit nástroj Claude (Anthropic). Rozsah použití a opravy jsou popsány v sekci
**Prohlášení o použití AI** v souboru `README.md` každé části.
