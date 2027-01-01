# 2. část – Elastic Stack

**Domácí fotovoltaika, počasí a spotové ceny elektřiny (1. 11. 2025 – 31. 10. 2026)**

## Obsah

1. [Úvod](#úvod)
2. [Data](#data)
3. [Konfigurace](#konfigurace)
4. [Šablony indexů, shardy a repliky](#šablony-indexů-shardy-a-repliky)
5. [Kontrola rozložení dat](#kontrola-rozložení-dat)
6. [Dotazy](#dotazy)
7. [Vizualizace](#vizualizace)
8. [Závěr](#závěr)
9. [Prohlášení o použití AI](#prohlášení-o-použití-ai)
10. [Zdroje](#zdroje)

## Úvod

Práce popisuje nasazení **Elastic Stacku 9.6.0** (Elasticsearch, Logstash, Kibana) v Dockeru a jeho využití
pro analýzu tří navzájem souvisejících datových sad za jeden rok:

- **denní energetická bilance domácí fotovoltaické elektrárny** 8 kWp s baterií (export z portálu SEMS+),
- **hodinové počasí** v místě elektrárny (Open-Meteo),
- **15minutové spotové ceny elektřiny** na denním trhu ČR (OTE, a.s.).

Ústřední otázka zní: *jak spolu souvisí výroba domácí FVE, počasí a cena elektřiny na trhu?* Data ukazují,
že FVE vyrábí nejvíc právě v hodinách, kdy je elektřina na trhu nejlevnější (o víkendech kolem poledne
i se zápornou cenou), a že zimní nízká výroba nevzniká slabým zářením za jasného dne, ale převahou zatažených dnů.

Čtenář se dozví:

- jak se data připravují v Pythonu (sjednocení času do UTC včetně přechodů na letní čas, odstranění osobních údajů,
  ošetření chybných hodnot) a co ukázala jejich analýza (`data/analyza_dat.ipynb`),
- jak je Elastic Stack složen, jak se jedním příkazem `docker compose up -d` nastaví zabezpečení, naimportují data
  šesti pipeline Logstashe a naimportuje dashboard, a proč je to celé idempotentní,
- jak jsou navrženy šablony indexů (mapování, shardy, repliky) a jak interpretovat stav `yellow` na jednom uzlu,
- 5 dotazů v Query DSL a 1 v ES|QL s výstupy a interpretací,
- 8 vizualizací v Kibana Lens spojených do jednoho dashboardu.

**Co součástí práce není** (a proč):

- **Více uzlů a šifrování (TLS)** – zadání dovoluje jeden uzel; na jednom uzlu není TLS pro transportní vrstvu
  povinné a porty jsou zveřejněné jen na `127.0.0.1`. Šablony jsou ale připravené tak, že by se na druhém uzlu
  repliky přiřadily samy (viz [Šablony](#šablony-indexů-shardy-a-repliky)).
- **Data streams a ILM** – data jsou uzavřená historická řada (jeden rok), nepřibývají průběžně; obyčejné indexy
  s vlastním `_id` jsou jednodušší a umožňují opakovaný import bez duplicit.
- **Hodinová výroba FVE** – SEMS+ exportuje jen denní součty, proto se výroba s cenami a počasím propojuje po dnech,
  hodinové chování se ukazuje na záření (počasí) a cenách.
- **Skutečný tarif domácnosti** – ceny z OTE jsou velkoobchodní ceny silové elektřiny bez distribuce, poplatků a DPH;
  ekonomické hodnocení FVE (úspora v Kč) by vyžadovalo smluvní ceny dodavatele, které nejsou veřejná data.
- **Elastic Agent, Beats, strojové učení** – data se podle zadání importují pouze Logstashem; detekce anomálií
  vyžaduje placenou licenci.

## Data

Podrobná analýza je v notebooku `data/analyza_dat.ipynb` (spuštěný, s vykreslenými výstupy).

| Soubor | Index | Záznamů | Granularita | Období |
|---|---|---:|---|---|
| `fve_zima.csv` | `fve` | 181 | 1 den | 1. 11. 2025 – 30. 4. 2026 |
| `fve_leto.csv` | `fve` | 184 | 1 den | 1. 5. 2026 – 31. 10. 2026 |
| `pocasi_zima.csv` | `pocasi` | 4 343 | 1 hodina | 1. 11. 2025 – 30. 4. 2026 |
| `pocasi_leto.csv` | `pocasi` | 4 417 | 1 hodina | 1. 5. 2026 – 31. 10. 2026 |
| `ceny_zima.csv` | `ceny` | 17 372 | 15 minut | 1. 11. 2025 – 30. 4. 2026 |
| `ceny_leto.csv` | `ceny` | 17 668 | 15 minut | 1. 5. 2026 – 31. 10. 2026 |

Celkem **52 165 dokumentů** ve 3 indexech (`fve` 365, `pocasi` 8 760, `ceny` 35 040). Každá kolekce je rozdělena
na zimní a letní pololetí; hranice 1. 5. 2026 odpovídá okamžiku, kdy byly elektrárně povoleny přetoky do sítě.

Hlavní zjištění z analýzy:

- Soubory nemají chybějící hodnoty kromě nabíjení a vybíjení baterie v 5 zimních dnech, kdy SEMS+ vykázal
  fyzikálně nemožné hodnoty (viz [Provedené úpravy](#provedené-úpravy-dat)).
- Roční výroba FVE je 8 559 kWh; měsíční výroba se liší až 25× (prosinec 58,6 kWh, červenec 1 446 kWh).
  Denní výroba silně koreluje s denním slunečním zářením (r = 0,92)
- Počasí: teplota −13,2 až 35,7 °C; v zimním pololetí je 64 % hodin zataženo, v letním 31 %.
- Ceny: minimum −500 EUR/MWh (1. 5. 2026, dolní limit trhu), maximum 692,19 EUR/MWh (červen 2026),
  1 122 čtvrthodin se zápornou cenou, z toho 385 v dubnu.
- Den přechodu na letní čas (29. 3. 2026) má 23 hodin a 92 čtvrthodin, den přechodu na zimní čas (25. 10. 2026)
  25 hodin a 100 čtvrthodin – to potvrzuje správné zpracování času.
- Všechny dny FVE mají záznam počasí i cen (propojitelnost přes `datum` 100 %); klíče `datum` (fve) a `cas_utc`
  (pocasi, ceny) jsou unikátní a zimní a letní soubory se nepřekrývají.

### Zdroje dat

| Data | Zdroj | Licence / podmínky | Získání |
|---|---|---|---|
| FVE | portál **SEMS+** – měsíční „Statistická zpráva elektrárny“ (12 souborů xlsx) | vlastní data (domácí FVE rodiny autora), použito se souhlasem | export z webu SEMS+, prosinec 2026 |
| Počasí | **Open-Meteo Historical Weather API**, bod 49,596° N, 13,834° E, 530 m n. m. (proměnné `temperature_2m`, `cloud_cover`, `shortwave_radiation`, `direct_radiation`, `diffuse_radiation`, `sunshine_duration`, `precipitation`, `snowfall`, `wind_speed_10m`) | CC BY 4.0 (Open-Meteo.com) | CSV z https://open-meteo.com/, staženo 29. 12. 2026 |
| Ceny | **OTE, a.s.** – roční zprávy o výsledcích trhů `Rocni_zprava_2025_V0_trhy_ERD.xlsx` a `Rocni_zprava_2026_V0_trhy_ERD.xlsx`, list „DT ČR“ (denní trh) | veřejně publikovaná data OTE, s uvedením zdroje | https://www.ote-cr.cz/, staženo 29. 12. 2026 |

Původní soubory nejsou součástí repozitáře: exporty SEMS+ obsahují adresu provozovatele a roční zprávy OTE mají
dohromady přes 60 MB (pokrývají celé roky a další trhy). Repozitář obsahuje skript `data/priprava_dat.py`,
kterým lze CSV z původních souborů znovu vytvořit, a výsledných 6 CSV (celkem 7,7 MB).

### Formát dat

Všechny soubory jsou CSV v UTF-8 s hlavičkou, oddělovač čárka, desetinná tečka, konce řádků LF, logické hodnoty
`true`/`false`, chybějící hodnota = prázdné pole. Společné sloupce, přes které se kolekce propojují:

| Sloupec | Typ v indexu | Význam |
|---|---|---|
| `datum` | `date` (`yyyy-MM-dd`) | místní kalendářní den (Europe/Prague) – propojení všech tří kolekcí |
| `cas_utc` | `date` | začátek hodiny/čtvrthodiny v UTC (pocasi, ceny) → `@timestamp` |
| `hodina` | `short` | místní hodina 0–23 (pocasi, ceny) |
| `mesic` | `keyword` | místní měsíc `RRRR-MM` (abecední řazení = časové) |
| `den_v_tydnu` | `keyword` | `1 po` … `7 ne` (číslo zajišťuje správné řazení v grafech) |
| `typ_dne` | `keyword` | `pracovni_den` / `vikend` / `svatek` (státní svátky ČR) |
| `obdobi` | `keyword` | `zima` / `leto` |

Specifické sloupce:

- **fve** – `vyroba_kwh`, `do_site_kwh` (přetoky), `nakup_kwh`, `nabijeni_kwh`, `vybijeni_kwh`, `baterie_anomalie`,
  dopočítané `vlastni_spotreba_vyroby_kwh`, `spotreba_domu_kwh`, `sobestacnost_pct`; popisné `elektrarna`, `obec`, `vykon_kwp`.
- **pocasi** – `teplota_c`, `oblacnost_pct`, `kategorie_oblacnosti` (jasno / polojasno / oblacno / zatazeno),
  `zareni_wm2` (globální), `zareni_prime_wm2`, `zareni_rozptylene_wm2`, `slunecni_svit_min`, `srazky_mm`, `snih_cm`,
  `vitr_kmh`, `cas_mistni`.
- **ceny** – `cena_eur_mwh`, `cena_czk_mwh`, `kurz_czk_eur`, `zaporna_cena`, `pasmo` (peak 8–20 h / offpeak),
  `ctvrthodina` (perioda dne 1–100), `interval` (např. `13:45-14:00`), zobchodovaná množství `mnozstvi_mwh`,
  `nakup_mwh`, `prodej_mwh`, `saldo_mwh`, `export_mwh`, `import_mwh`, `cas_mistni`.

### Provedené úpravy dat

Všechny úpravy provádí `data/priprava_dat.py` (Python, pandas, openpyxl):

1. **Ochrana osobních údajů** – z exportu SEMS+ se nepřebírá adresa provozovatele; zůstává jen název
   „FVE Voltuš“ a obec „Rožmitál pod Třemšínem“.
2. **Sjednocení času do UTC.**
   - Open-Meteo vrací celé období v **pevném posunu GMT+1** (každý den 24 hodin, `utc_offset_seconds = 3600`,
     ověřeno i polohou poledního maxima záření). Čas se převede na UTC odečtením posunu a z UTC na místní čas
     Europe/Prague *s* letním časem → `datum`, `hodina`, `cas_mistni`.
   - OTE číslují periody od **místní půlnoci**; den změny času má 92 nebo 100 period. Čas periody n se proto
     počítá jako *místní půlnoc převedená na UTC + (n − 1) × 15 min* – jinak by se 25. 10. 2026 dvakrát
     opakovaná hodina 2:00 přepsala.
3. **Chybná data baterie** – SEMS+ v 5 zimních dnech hlásí např. nabíjení vyšší než výroba + nákup nebo vybíjení
   přes dvojnásobek kapacity baterie (10 kWh). Tyto hodnoty jsou nahrazeny prázdnou hodnotou a den označen
   `baterie_anomalie = true`; ostatní hodnoty dne zůstávají. Prázdná pole Logstash do dokumentu nezapisuje
   (`skip_empty_columns`), takže agregace s nimi nepočítají.
4. **Odvozené ukazatele** – `vlastni_spotreba_vyroby_kwh = výroba − přetoky`, `spotreba_domu_kwh = vlastní spotřeba
   výroby + nákup`, `sobestacnost_pct` (podíl spotřeby pokrytý vlastní výrobou). Nezávisí na datech baterie.
5. **Kategorie pro agregace** – `mesic`, `den_v_tydnu`, `typ_dne`, `obdobi`, `pasmo`, `kategorie_oblacnosti`,
   `zaporna_cena` jsou předpočítané z *místního* času, aby šly v Kibaně použít jako kategorie (heatmapa, treemap)
   a výsledky odpovídaly českému kalendáři.
6. **Formát** – logické hodnoty jako `true`/`false` (filtr `csv` v Logstashi je převede na boolean), čísla
   SEMS+ s mezerou jako oddělovačem tisíců převedena na čísla, slunečný svit ze sekund na minuty.

Skript končí chybou, pokud FVE nemá přesně 365 dní nebo jsou v cenách duplicitní časy.

## Konfigurace

- **Verze:** Elasticsearch, Logstash a Kibana **9.6.0** (oficiální obrazy `docker.elastic.co`), licence Basic.
- **Uzly:** 1 uzel Elasticsearch (`discovery.type: single-node`).
- **Import:** výhradně Logstash, **6 pipeline** (jedna na datový soubor) registrovaných v `elk/logstash/config/pipelines.yml`.
- **Mapování:** 3 composable šablony `elk/logstash/template/{fve,pocasi,ceny}.json`, nahrávané Logstashem.
- **Zabezpečení:** zapnuté (`xpack.security.enabled: true`); hesla z `.env`; Logstash zapisuje vlastním uživatelem
  s minimálními oprávněními.
- **Dashboard:** export `results/dashboard.ndjson` se při startu automaticky naimportuje.

Struktura:

```
2 - Elastic Stack/
├── docker-compose.yml, .env.example, README.md, HOWTO.md
├── data/                     6 × CSV, priprava_dat.py, analyza_dat.ipynb, requirements.txt
├── elk/
│   ├── elasticsearch/config/elasticsearch.yml
│   ├── kibana/config/kibana.yml
│   ├── logstash/config/{logstash.yml, pipelines.yml}
│   ├── logstash/pipeline/{fve,pocasi,ceny}_{zima,leto}.conf
│   ├── logstash/template/{fve,pocasi,ceny}.json
│   ├── setup/{setup.sh, import-dashboard.sh, check.sh, run-queries.sh}
│   └── queries/queries.txt
└── results/                  dashboard.ndjson, img/, README.md, HOWTO.md
```

Stav Logstashe (sincedb, záznamy o dokončených souborech) není v adresáři `elk/logstash/data` repozitáře,
ale v pojmenovaném volume `ls-data` – jde o soubory vznikající za běhu, které do Gitu nepatří.

### Popis docker-compose.yml

#### Služby

| Služba | Obraz a verze | Účel v architektuře |
|---|---|---|
| `elasticsearch` | `docker.elastic.co/elasticsearch/elasticsearch:9.6.0` | jediný uzel clusteru `fve-elk` (všechny role), ukládá indexy `fve`, `pocasi`, `ceny` a systémové indexy Kibany |
| `setup` | stejný obraz jako Elasticsearch (bash + curl) | jednorázově nastaví hesla `elastic` a `kibana_system`, vytvoří roli `logstash_writer` a uživatele `logstash_internal`; skončí kódem 0 |
| `logstash` | `docker.elastic.co/logstash/logstash:9.6.0` | 6 pipeline: čte CSV, převádí typy, nastavuje `@timestamp`, nahrává šablony a zapisuje dokumenty |
| `kibana` | `docker.elastic.co/kibana/kibana:9.6.0` | webové rozhraní: Discover, Dev Tools (dotazy), Lens a dashboard |
| `dashboard-import` | stejný obraz jako Elasticsearch | jednorázově naimportuje `results/*.ndjson` do Kibany přes `POST /api/saved_objects/_import?overwrite=true`; skončí kódem 0 |

Obraz Elasticsearch je pro obě jednorázové služby použit záměrně: obsahuje `bash` i `curl`, je už stažený
a verze nástrojů odpovídá clusteru (kotva `x-elastic-image` v compose).

#### Porty

| Port hostitele | Služba | Účel |
|---|---|---|
| `127.0.0.1:${ES_PORT}` → 9200 (výchozí 9200) | elasticsearch | REST API (dotazy, `_cat` API) |
| `127.0.0.1:${KIBANA_PORT}` → 5601 (výchozí 5601) | kibana | webové rozhraní |

Porty jsou navázány jen na `127.0.0.1`, takže nejsou dostupné z místní sítě. Port 9300 (transport mezi uzly)
se nezveřejňuje – jediný uzel ho nepotřebuje. API Logstashe (9600) naslouchá jen uvnitř kontejneru
(`api.http.host: 127.0.0.1`) pro healthcheck; port 5044 (Beats), který obraz Logstashe deklaruje, se nepoužívá
ani nezveřejňuje. Služby mezi sebou komunikují jen v síti Docker.

#### Volumes

| Volume / bind mount | Služba | Obsah | Přežije restart |
|---|---|---|---|
| `es-data` → `/usr/share/elasticsearch/data` | elasticsearch | indexy, stav clusteru, uživatelé a role, uložené objekty Kibany (dashboard) | ano (smaže jen `down -v`) |
| `ls-data` → `/usr/share/logstash/data` | logstash | sincedb (přečtená pozice v souborech), `dokonceno_*.log`, fronta | ano – díky tomu restart data nenačte znovu |
| `kibana-data` → `/usr/share/kibana/data` | kibana | lokální data Kibany (UUID instance) | ano |
| `./elk/elasticsearch/config/elasticsearch.yml` (ro) | elasticsearch | konfigurace uzlu | – |
| `./elk/kibana/config/kibana.yml` (ro) | kibana | konfigurace Kibany | – |
| `./elk/logstash/config/*.yml`, `pipeline/`, `template/` (ro) | logstash | konfigurace, pipeline, šablony | – |
| `./data` → `/usr/share/logstash/csv` (ro) | logstash | 6 vstupních CSV | – |
| `./elk/setup` → `/setup` (ro) | setup, dashboard-import | skripty | – |
| `./elk/queries` → `/queries` (ro) | setup | `queries.txt` pro `run-queries.sh` | – |
| `./results` → `/results` (ro) | dashboard-import | `dashboard.ndjson` | – |

Všechny bind mounty jsou jen pro čtení (`:ro`) – kontejnery nemohou měnit soubory repozitáře a vstupní CSV se
po přečtení nemažou ani nepřesouvají.

#### Proměnné prostředí

Proměnné se čtou ze souboru `.env` (vzor `.env.example`); Compose je dosazuje do `docker-compose.yml`.

| Proměnná | Použití |
|---|---|
| `ELASTIC_VERSION` | verze všech tří obrazů (jedna hodnota zaručuje stejnou verzi ES, LS a Kibany) |
| `ELASTIC_PASSWORD` | heslo superuživatele `elastic` (počáteční heslo ES, setup, přihlášení do Kibany, healthcheck, skripty) |
| `KIBANA_SYSTEM_PASSWORD` | heslo vestavěného uživatele `kibana_system`, kterým se Kibana připojuje k ES |
| `LOGSTASH_INTERNAL_PASSWORD` | heslo uživatele `logstash_internal`; v pipeline jako `${LOGSTASH_INTERNAL_PASSWORD}` |
| `KIBANA_ENCRYPTION_KEY` | klíč (≥ 32 znaků) pro šifrování uložených objektů, relací a sestav Kibany |
| `ES_PORT`, `KIBANA_PORT` | porty na hostiteli |
| `DATA_DIR`, `ELK_DIR`, `RESULTS_DIR` | cesty k datům, konfiguraci a výsledkům |
| `ES_JAVA_OPTS`, `LS_JAVA_OPTS` | velikost haldy JVM |
| `ES_MEM_LIMIT`, `LS_MEM_LIMIT`, `KIBANA_MEM_LIMIT` | paměťové limity kontejnerů |

Hesla se nikde v konfiguraci nevyskytují přímo: `kibana.yml` i pipeline používají zápis `${PROMĚNNÁ}`, který
Kibana a Logstash nahradí z prostředí kontejneru. Soubor `.env` je v `.gitignore`.

#### Sítě

Všechny služby jsou v jedné uživatelské síti `elk` (název `fve-elk`). Docker v ní poskytuje DNS podle názvu
služby, proto se služby adresují `http://elasticsearch:9200` (Logstash, Kibana, setup) a `http://kibana:5601`
(dashboard-import). Komunikace uvnitř sítě je HTTP bez TLS (viz `elasticsearch.yml`), autentizace je ale vždy povinná.

#### Závislosti a pořadí startu

```
elasticsearch (healthy) ──► setup (completed_successfully) ──┬──► logstash (healthy) ──┐
                                                              └──► kibana (healthy) ────┴──► dashboard-import (completed)
```

| Služba | `depends_on` | Healthcheck |
|---|---|---|
| elasticsearch | – | `curl` na `_cluster/health?wait_for_status=yellow&timeout=5s` jako `elastic`, úspěch při `"status":"green"` nebo `"yellow"`; interval 10 s, timeout 10 s, 60 pokusů, `start_period` 60 s, `start_interval` 5 s |
| setup | elasticsearch `service_healthy` | – (jednorázová) |
| logstash | elasticsearch `service_healthy`, setup `service_completed_successfully` | `curl localhost:9600/_node/pipelines` obsahuje `ceny_leto` (= všechny pipeline načteny); 10 s / 5 s / 30 pokusů, `start_period` 60 s |
| kibana | setup `service_completed_successfully` | `curl -I localhost:5601` vrátí `HTTP/1.1 302 Found` (přesměrování na přihlášení; během startu vrací 503); 10 s / 10 s / 60 pokusů, `start_period` 90 s |
| dashboard-import | kibana `service_healthy`, logstash `service_healthy` | – (jednorázová) |

Stav `yellow` je pro healthcheck Elasticsearch dostatečný: znamená, že všechny primární shardy jsou aktivní
a data jsou úplná – na jednom uzlu jen nemohou být přiřazeny repliky (viz [Kontrola rozložení dat](#kontrola-rozložení-dat)).
Logstash čeká na `setup`, protože bez uživatele `logstash_internal` by se nepřihlásil; Kibana ze stejného důvodu
(heslo `kibana_system`). Import dashboardu čeká i na Logstash, aby data views odkazovaly na existující indexy.

#### Inicializační skripty

1. **`elk/setup/setup.sh`** (služba `setup`) – volá REST API jako `elastic`:
   - `POST /_security/user/elastic/_password` a `POST /_security/user/kibana_system/_password` – hesla podle `.env`,
   - `PUT /_security/role/logstash_writer` – role s oprávněními: cluster `monitor` (Logstash ověřuje verzi a licenci),
     `manage_index_templates` (nahrání šablon); na indexech `fve`, `pocasi`, `ceny` jen `create_index`, `create_doc`,
     `index`, `view_index_metadata`. Logstash tedy nemůže číst data, mazat indexy ani zapisovat jinam,
   - `PUT /_security/user/logstash_internal` – uživatel s touto rolí.

   Každé volání kontroluje stavový kód 200, jinak skript skončí chybou a Logstash ani Kibana se nespustí.
2. **Logstash** při startu každé pipeline nahraje šablonu (`manage_template`) a začne číst svůj CSV.
3. **`elk/setup/import-dashboard.sh`** (služba `dashboard-import`) – pro každý `results/*.ndjson` zavolá
   `POST /api/saved_objects/_import?overwrite=true` s hlavičkou `kbn-xsrf: true`; když soubor chybí, skončí úspěšně.

**Idempotence – co se stane při opakovaném spuštění:**

| Krok | Proč nepoškodí data |
|---|---|
| hesla, role, uživatel | všechna volání „nastav na hodnotu“ (`PUT`, změna hesla); opakování jen srovná stav s `.env` |
| šablony | `template_overwrite => true` – šablona se přepíše stejným obsahem |
| import dat | `document_id` z dat (`datum` resp. `cas_utc`) + `action => "index"` – opakovaný import dokument přepíše, nevznikne duplicita; sincedb ve volume `ls-data` navíc zajistí, že se po restartu soubor vůbec nečte znovu |
| dashboard | `overwrite=true` – objekty se stejným ID se přepíšou |

Ověřeno: po restartu kontejnerů zůstávají počty dokumentů 365 / 8 760 / 35 040.

#### Omezení prostředků

| Služba | Halda JVM | `mem_limit` | Zdůvodnění |
|---|---|---|---|
| elasticsearch | 1 GB (`-Xms1g -Xmx1g`) | 2 GB | halda nejvýše polovina paměti kontejneru – zbytek potřebuje Lucene pro cache souborového systému a off-heap struktury; stejné `Xms` a `Xmx` brání změnám velikosti haldy za běhu; 1 GB stačí pro ~17 MB dat |
| logstash | 768 MB | 1,5 GB | 6 pipeline po 1 workeru s malými dávkami; rezerva pro mimo-haldovou paměť JVM |
| kibana | – (Node.js) | 1,5 GB | běžná spotřeba Kibany 9.x je kolem 1 GB |

Celkem stack potřebuje asi 5 GB paměti pro kontejnery (viz `HOWTO.md`). Při běhu je vhodné zastavit 1. část práce.

### Konfigurační soubory

- **`elasticsearch.yml`** – `cluster.name: fve-elk`, `node.name: es01`, `network.host: 0.0.0.0` (dostupnost ze sítě
  Docker), `discovery.type: single-node` (uzel nehledá další uzly a sám se zvolí hlavním), `xpack.security.enabled: true`,
  `xpack.security.http.ssl.enabled: false` a `transport.ssl.enabled: false` (na jednom uzlu TLS není povinné),
  `xpack.license.self_generated.type: basic`.
- **`kibana.yml`** – připojení `elasticsearch.hosts`, přihlášení `kibana_system` heslem z prostředí, šifrovací klíče
  `xpack.encryptedSavedObjects`, `xpack.security`, `xpack.reporting`, vypnutá telemetrie.
- **`logstash.yml`** – `api.http.host: 127.0.0.1`, `pipeline.ecs_compatibility: disabled` (pole zůstávají pod
  vlastními názvy, nepřejmenovávají se podle ECS), `config.reload.automatic: false`.
- **`pipelines.yml`** – 6 pipeline, každá s `pipeline.id` a `path.config` k vlastnímu souboru; `pipeline.workers: 1`
  (malé soubory, zachované pořadí), u cen `pipeline.batch.size: 500` (víc řádků v jedné hromadné žádosti).

### Pipeline Logstashe

Každá pipeline (např. `elk/logstash/pipeline/ceny_leto.conf`) má v hlavičce popis příchozích zpráv a sloupce
s datovými typy. Struktura:

```
input  { file { path => ".../ceny_leto.csv"  mode => "read"  start_position => "beginning"
                file_completed_action => "log"  file_completed_log_path => ".../dokonceno_ceny_leto.log"
                sincedb_path => ".../sincedb_ceny_leto"  codec => plain { charset => "UTF-8" } } }
filter { csv { separator => ","  skip_header => true  skip_empty_columns => true
               columns => [ ... přesně podle hlavičky ... ]  convert => { "hodina" => "integer" ... } }
         date { match => ["cas_utc", "ISO8601"]  target => "@timestamp" }
         mutate { remove_field => ["message", "path", "host", "@version", "event", "log"] } }
output { elasticsearch { ... } }
```

| Volba | Proč |
|---|---|
| `mode => "read"` | soubor se přečte celý a jednou (ne sledování připisovaných řádků jako u logů) |
| `file_completed_action => "log"` | výchozí akce režimu read je **smazat** soubor; zde se jen zapíše do logu (CSV je navíc připojeno jen pro čtení) |
| `sincedb_path` ve volume `ls-data` | pamatuje si přečtenou pozici; restart kontejneru soubor nenačte znovu |
| `skip_header => true` | přeskočí hlavičku – funguje jen tehdy, když `columns` přesně odpovídá prvnímu řádku (ověřeno skriptem) |
| `skip_empty_columns` | prázdné hodnoty (chybná data baterie) se do dokumentu nezapíšou |
| `convert` | typy už v události (integer, float, boolean); konečné typy v indexu určuje šablona |
| `date` | `@timestamp` z `cas_utc` (UTC, ISO 8601); u FVE z `datum` s `timezone => "Europe/Prague"` → místní půlnoc dne |
| `mutate remove_field` | technická pole vstupu `file` nejsou součástí dat |

Výstup do Elasticsearch:

| Volba | Hodnota | Význam |
|---|---|---|
| `hosts`, `user`, `password` | `http://elasticsearch:9200`, `logstash_internal`, `${LOGSTASH_INTERNAL_PASSWORD}` | připojení vlastním uživatelem s rolí `logstash_writer` |
| `index` | `fve` / `pocasi` / `ceny` | obě pipeline jedné kolekce zapisují do společného indexu (názvy záměrně nezačínají `logs-`, aby nezasahovaly vestavěné šablony data streams) |
| `data_stream` | `"false"` | obyčejný index, ne data stream |
| `ilm_enabled` | `false` | bez správy životního cyklu – jinak by Logstash zapisoval přes alias a vlastní politiku |
| `document_id` | `%{datum}` (fve), `%{cas_utc}` (pocasi, ceny) | `_id` z dat = idempotentní import |
| `action` | `"index"` | vložení nebo přepsání dokumentu se stejným `_id` |
| **`manage_template`** | `true` | Logstash před prvním zápisem sám nahraje šablonu do Elasticsearch (při `false` by šablonu musel nahrát někdo jiný) |
| **`template`** | `/usr/share/logstash/template/<kolekce>.json` | cesta k souboru se šablonou v kontejneru |
| **`template_name`** | `fve` / `pocasi` / `ceny` | název šablony v Elasticsearch (`GET _index_template/<název>`) |
| **`template_overwrite`** | `true` | existující šablona stejného jména se přepíše – změna souboru se po restartu projeví; bez toho by Logstash ponechal starou verzi |
| `template_api` | `"composable"` | použije `_index_template` (composable šablony); legacy API `_template` je zastaralé |

## Šablony indexů, shardy a repliky

Šablony `elk/logstash/template/{fve,pocasi,ceny}.json` jsou **composable index templates**:

```json
{
  "index_patterns": ["ceny"],
  "priority": 200,
  "_meta": { "popis": "Výsledky denního trhu OTE (ČR), 1 dokument = 1 čtvrthodina" },
  "template": {
    "settings": { "index": { "number_of_shards": 1, "number_of_replicas": 1 } },
    "mappings": { "dynamic": false, "properties": { "@timestamp": { "type": "date" }, ... } }
  }
}
```

- **`index_patterns`** je přesný název indexu – šablona se nemůže omylem uplatnit na jiné indexy.
- **`priority: 200`** – vyšší než vestavěné šablony Elasticsearch (např. `logs` a `metrics` pro vzory `logs-*-*`,
  `metrics-*-*` mají prioritu 100); kdyby se vzory překrývaly, uplatní se šablona s vyšší prioritou.
- **`dynamic: false`** – pole, která v mapování nejsou, se neindexují (zůstanou jen v `_source`). Typy tak určuje
  výhradně šablona, ne odhad podle první hodnoty (dynamické mapování by např. `mesic` „2025-11“ mohlo považovat za datum
  a `hodina` za `long`).

### Mapování

| Typ | Pole | Zdůvodnění |
|---|---|---|
| `date` (`strict_date_optional_time`) | `@timestamp`, `cas_utc` | časová osa, rozsahové dotazy, `date_histogram` |
| `date` (`yyyy-MM-dd`) | `datum` | kalendářní den; Elasticsearch ukládá datum jako půlnoc UTC (Kibana ho proto v pražském čase zobrazí s 01:00/02:00 – pro časovou osu se používá `@timestamp`) |
| `keyword` | `mesic`, `den_v_tydnu`, `typ_dne`, `obdobi`, `pasmo`, `kategorie_oblacnosti`, `elektrarna`, `obec`, `interval`, `cas_mistni` | kategorie pro agregace `terms`, filtry `term`/`wildcard`, řazení; fulltext (`text`) není potřeba |
| `float` | všechny měřené hodnoty (kWh, EUR/MWh, °C, W/m², mm …) | 4 bajty, přesnost ~7 platných číslic stačí; viz poznámka níže |
| `short` | `hodina`, `ctvrthodina`, `oblacnost_pct` | malá celá čísla (rozsahy, `terms` jako kategorie v heatmapě) |
| `boolean` | `baterie_anomalie`, `zaporna_cena` | filtry `term` (dotaz 1, treemap) |

Poznámka k `float`: 32bitové číslo neuloží např. −9,83 přesně, proto agregace `min` vrací −9,829999923706055
(dotaz 3). Pro peněžní hodnoty by byl přesnější typ `scaled_float` se `scaling_factor: 100` (uloží se jako
celé číslo setin); pro tuto analýzu je odchylka v 7. platné číslici zanedbatelná.

### Počet shardů a replik

- **1 primární shard** – největší index `ceny` má 8 MB. Elastic doporučuje shardy o velikosti desítek GB;
  každý shard má vlastní režii (Lucene index, segmenty, paměť pro metadata). Více shardů by na jednom uzlu nepřineslo
  paralelismus navíc, jen režii, a u agregací by navíc zvýšilo nepřesnost `terms` (počítají se po shardech).
- **1 replika** – šablony jsou napsané tak, aby fungovaly i ve víceuzlovém clusteru: po přidání druhého uzlu by se
  repliky přiřadily automaticky a cluster by přežil výpadek jednoho uzlu bez změny šablon. Na jednom uzlu se replika
  přiřadit **nemůže** – Elasticsearch nikdy neumístí repliku na stejný uzel jako její primární shard (pravidlo
  `same_shard`), protože by při výpadku uzlu nechránila před ztrátou dat. Stav clusteru je proto **yellow**.
  Alternativou by bylo `number_of_replicas: 0` (cluster green), ale ztratila by se tím informace, kolik kopií dat
  má produkční nasazení mít, a přechod na více uzlů by vyžadoval změnu šablon.

## Kontrola rozložení dat

Výstupy skriptu `elk/setup/check.sh` po čistém startu (`docker compose down -v` a `up -d`; spuštění viz `HOWTO.md`):

```
GET /_cluster/health
  "status" : "yellow", "number_of_nodes" : 1, "number_of_data_nodes" : 1,
  "active_primary_shards" : 61, "active_shards" : 61, "unassigned_shards" : 6,
  "unassigned_primary_shards" : 0, "active_shards_percent_as_number" : 91.04

GET /_cat/indices/fve,pocasi,ceny?v
health status index  pri rep docs.count store.size pri.store.size
yellow open   ceny     1   1      35040        8mb            8mb
yellow open   fve      1   1        365     95.7kb         95.7kb
yellow open   pocasi   1   1       8760      1.4mb          1.4mb

GET /_cat/shards/fve,pocasi,ceny?v
index  shard prirep state       docs  store node unassigned.reason
ceny   0     p      STARTED    35040    8mb es01
ceny   0     r      UNASSIGNED                   INDEX_CREATED
fve    0     p      STARTED      365 95.7kb es01
fve    0     r      UNASSIGNED                   INDEX_CREATED
pocasi 0     p      STARTED     8760  1.4mb es01
pocasi 0     r      UNASSIGNED                   INDEX_CREATED

GET /_cat/allocation?v
shards disk.indices disk.used disk.avail disk.total disk.percent host       node
    61         17mb    63.9gb    942.8gb   1006.8gb            6 172.19.0.2 es01
     6                                                                     UNASSIGNED
```

**Interpretace:**

- **`_cat/indices`** – všechny tři indexy mají 1 primární shard a 1 repliku podle šablon a přesně očekávaný počet
  dokumentů (365, 8 760, 35 040 = součet obou pololetí). `store.size` se rovná `pri.store.size`, protože data
  existují jen v primárních shardech. Stav indexů je **yellow** = primární shardy aktivní (data dostupná a úplná),
  repliky chybí.
- **`_cat/shards`** – primární shardy (`p`) jsou `STARTED` na uzlu `es01`, repliky (`r`) `UNASSIGNED` s důvodem
  `INDEX_CREATED` (nebyly přiřazeny od vytvoření indexu). Proč, ukazuje `_cluster/allocation/explain`:
  rozhodovací pravidlo **`same_shard` → NO**: *„a copy of this shard is already allocated to this node“* – kopie
  na stejném uzlu je zakázaná.
- **`_cluster/health`** – 61 aktivních primárních shardů (3 naše + systémové indexy Kibany a Elasticsearch),
  6 nepřiřazených. Výpis nepřiřazených shardů ukazuje, že vedle našich 3 replik jde o repliky 3 systémových indexů,
  které Kibana 9.6 vytváří s jednou replikou (`.kibana-threat-reports`, `.threat-intel-indicators`,
  `.kibana-threat-intel-sources`). Ostatní systémové indexy mají `auto_expand_replicas: 0-1`, takže na jednom uzlu
  repliky nevytvářejí. `unassigned_primary_shards: 0` potvrzuje, že žádná data nechybí (jinak by byl stav **red**).
  `active_shards_percent` 91,0 % = 61 / 67. Počet systémových indexů se mezi starty mírně liší (při jiném běhu 59) podle toho, které funkce Kibana inicializovala; počty dokumentů a stav našich indexů jsou vždy stejné.
- **`_cat/allocation`** – jediný uzel nese všech 61 shardů (17 MB dat), disk je zaplněn na 6 %, tedy hluboko pod
  hranicemi `watermark` (85 / 90 / 95 %), při nichž by Elasticsearch přestal shardy přidělovat. Řádek `UNASSIGNED`
  sčítá 6 nepřiřazených replik.
- **Šablony** – `GET _index_template/<název>` potvrzuje, že Logstash nahrál všechny tři šablony s prioritou 200
  a nastavením 1 shard / 1 replika.

Kdyby se do clusteru přidal druhý uzel, repliky by se na něj automaticky přiřadily a stav by se změnil na green;
nastavením `PUT /fve,pocasi,ceny/_settings {"index.number_of_replicas": 0}` lze green dosáhnout i na jednom uzlu.

## Dotazy

Dotazy jsou v souboru `elk/queries/queries.txt` ve formátu konzole Dev Tools včetně výstupů, vysvětlení
a interpretace. Všechny lze spustit najednou skriptem `run-queries.sh` (viz `HOWTO.md`).

| Č. | Index | Zadání | Použité prvky |
|---|---|---|---|
| 1 | ceny | 10 nejlevnějších čtvrthodin se zápornou cenou o víkendech a svátcích v létě kolem poledne | `bool`/`filter` (`term`, `terms`, `range`), `sort` (2 klíče), `track_total_hits`, `_source` |
| 2 | pocasi | polední záření a teplota při jasnu a polojasnu podle pololetí | `wildcard` (`*jasno`), vnořené `terms`, `avg`, `max` |
| 3 | ceny | měsíční statistika cen a počet záporných čtvrthodin | **pokročilý:** `date_histogram` s `time_zone`, `extended_bounds`, `stats`, agregace `filter` |
| 4 | fve | měsíční bilance a soběstačnost, seřazeno podle výroby | **pokročilý:** `sum`, pipeline agregace `bucket_script` (2×), `bucket_sort` |
| 5 | ceny | rozdělení cen podle pásma a typu dne v roce 2026 | **pokročilý:** `range` s `time_zone`, vnořené `terms`, `percentiles` (5/50/95) |
| 6 | ceny | totéž co dotaz 3 v **ES\|QL** | `FROM`, `STATS … BY`, `CASE`, `EVAL`, `ROUND`, `SORT`; porovnání s DSL |

**Hlavní výsledky:**

- 1.5. 2026 (svátek) byla cena kolem poledne na dolním limitu −500 EUR/MWh; v letním pololetí bylo
  460 záporných víkendových a svátečních poledních čtvrthodin (dotaz 1).
- Polední záření za jasna je v zimě asi 68 % letního; nízká zimní výroba je dána hlavně malým počtem jasných hodin (dotaz 2).
- Záporné ceny jsou sezónní (duben 13,4 % čtvrthodin, prosinec–leden žádné); měsíční průměr 81,8 (duben) až
  181,0 EUR/MWh (říjen) (dotaz 3).
- Soběstačnost domu je v létě 66–84 %, v zimě 4–14 %; v létě se doma spotřebuje jen 50–57 % výroby (dotaz 4).
- V pracovní dny je offpeak dražší než peak – polední výroba FVE stlačuje cenu uvnitř pásma peak (dotaz 5).

**Porovnání ES|QL a Query DSL (dotazy 3 a 6):** oba dotazy vrátily ve všech 12 měsících stejné počty, minima, maxima,
průměry a počty záporných čtvrthodin.

| Hledisko | Query DSL (dotaz 3) | ES\|QL (dotaz 6) |
|---|---|---|
| zápis | vnořený JSON (~25 řádků), agregace jako strom | jeden řádek s rourami `\|`, čte se shora dolů jako SQL |
| výstup | strom bucketů v JSON (`buckets[].cena.avg`) | plochá tabulka (`format=txt`, `csv`, `json`) |
| časové skupiny | `date_histogram` s `time_zone` přímo nad `@timestamp` | `DATE_TRUNC`/`BUCKET` pracují ve výchozím stavu v UTC – pro místní měsíce bylo použito předpočítané pole `mesic` |
| podmíněný počet | agregace `filter` | `SUM(CASE(zaporna_cena, 1, 0))` |
| dopočet ze skupin | pipeline agregace `bucket_script` | `EVAL` (podíl záporných čtvrthodin jedním výrazem) |
| vhodné pro | složité vnořené agregace, percentily, pipeline agregace, aplikace | rychlou analýzu, tabulkové výstupy, Discover v Kibaně |

ES|QL je výrazně stručnější a výsledek je přímo čitelná tabulka; Query DSL nabízí jemnější kontrolu nad agregacemi
(časová pásma, `extended_bounds`, vnořování) a jeho výstup je vhodnější pro strojové zpracování.

## Vizualizace

Dashboard **„FVE, počasí a ceny elektřiny“** obsahuje 8 vizualizací vytvořených v editoru **Lens**, každou jiného typu:
Metric, Gauge, Bar, Area, Donut, Line, Heatmap, Treemap. Grafy jsou Bar, Area, Line, Donut a Treemap; heatmapa je
typu kategoriální × kategoriální × metrika (`hodina` jako 24 kategorií × `den_v_tydnu` × medián ceny).
Dashboard má uložený časový rozsah 1. 11. 2025 – 1. 11. 2026 a je rozvržen tematicky: nahoře FVE, uprostřed počasí,
dole ceny. Vizualizace jsou propojené společným časovým filtrem a filtry z kliknutí (např. klik na měsíc v grafu
bilance přepočítá výrobu a soběstačnost pro daný měsíc).

Popis jednotlivých vizualizací je v `results/README.md`, postup jejich tvorby v `results/HOWTO.md`.
Export je v `results/dashboard.ndjson` (3 data views + dashboard s vizualizacemi uloženými přímo v panelech).

## Závěr

Řešení splňuje zadání: Elastic Stack 9.6.0 se spustí jedním příkazem, zabezpečení zůstává zapnuté a nastavuje se
automaticky, data se importují výhradně Logstashem šesti pipeline se šablonami, dotazy i dashboard jsou zdokumentované
s výstupy a dashboard se po startu sám naimportuje. Opakovaný start nic nezdvojí.

**Silné stránky:**

- vlastní reálná data s praktickou otázkou a tři kolekce, které se smysluplně propojují (den, hodina, čas UTC),
- pečlivé zpracování času – převod pevného posunu Open-Meteo a period OTE na UTC včetně dnů změny času, ověřené
  počty hodin a čtvrthodin,
- bezpečnost podle principu nejmenších oprávnění (Logstash nesmí číst ani mazat), hesla jen v `.env`,
- výsledky se navzájem potvrzují: dotazy 1, 3 a 5, heatmapa i treemap ukazují stejný jev – polední a víkendové
  propady cen způsobené výrobou FVE.

**Slabiny a omezení:**

- jeden uzel – stav yellow, žádná odolnost proti výpadku (záměrně, viz šablony),
- FVE jen v denních součtech; hodinové propojení výroby s cenou by vyžadovalo jiný export,
- data baterie ze SEMS+ jsou nespolehlivá (většinou nulová), proto soběstačnost nezahrnuje vliv baterie odděleně,
- ceny jsou velkoobchodní, ne ceny pro domácnost,
- typ `float` u cen dává drobné zaokrouhlovací odchylky (lepší by byl `scaled_float`).

**Závěry z dat:** domácí FVE 9,6 kWp vyrobila za rok 8 559 kWh a pokryla 44 % spotřeby domu; v létě je soběstačnost
až 84 %, v zimě pod 15 %. Výroba je nejvyšší v hodinách s nejnižší tržní cenou – letní polední medián je 49 EUR/MWh,
večerní 197 EUR/MWh, o víkendech jsou polední ceny často záporné. Přetoky do sítě mají proto v létě malou tržní
hodnotu, zatímco přesun energie z poledne na večer (baterie, ohřev vody, řízení spotřeby) má ekonomický smysl.

**Možné pokračování:** hodinová data FVE (Modbus nebo API střídače) a jejich propojení s cenami přes ES|QL
`LOOKUP JOIN`, výpočet hodnoty přetoků v Kč podle spotové ceny, předpověď výroby z předpovědi počasí,
průběžný import nových dat (data stream s ILM) a druhý uzel pro green cluster.

## Prohlášení o použití AI

Při práci byl použit nástroj **Claude (Anthropic, model Claude Opus 5.5)** v rozhraní claude.ai, a to pro:

- návrh struktury dat, skript pro přípravu dat (`data/priprava_dat.py`) a notebook s analýzou,
- `docker-compose.yml`, konfigurační soubory Elastic Stacku, 6 pipeline, 3 šablony, skripty `setup.sh`,
  `import-dashboard.sh`, `check.sh`, `run-queries.sh`,
- návrh 6 dotazů a jejich interpretace a text dokumentace.

Vizualizace a dashboard jsem v Kibaně vytvářel sám podle návrhu; veškerý výstup jsem spouštěl na vlastním počítači
(Windows 11, Docker Desktop), ověřoval a podle výsledků upravoval. Co bylo nutné opravit:

- poslední příkaz `check.sh` volal `GET /_index_template/fve,pocasi,ceny` – API šablon nepřijímá seznam názvů
  oddělený čárkou (chyba 400); opraveno na volání po jednom,
- přesměrování výstupu v PowerShellu (`>`) ukládá soubory v UTF-16 – v návodech nahrazeno `Out-File -Encoding utf8`,

## Zdroje

- Anthropic. *Claude* [nástroj AI]. https://claude.ai
- Docker. *Docker Compose – Control startup and shutdown order*. https://docs.docker.com/compose/how-tos/startup-order/
- Docker. *Docker Desktop* [nástroj pro běh kontejnerů]. https://www.docker.com/products/docker-desktop/
- Elastic. *Cluster allocation explain API*. https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-cluster-allocation-explain
- Elastic. *Composable index templates*. https://www.elastic.co/docs/manage-data/data-store/templates
- Elastic. *Csv filter plugin* (Logstash). https://www.elastic.co/docs/reference/logstash/plugins/plugins-filters-csv
- Elastic. *Elasticsearch output plugin* (Logstash). https://www.elastic.co/docs/reference/logstash/plugins/plugins-outputs-elasticsearch
- Elastic. *ES|QL reference*. https://www.elastic.co/docs/reference/query-languages/esql
- Elastic. *File input plugin* (Logstash). https://www.elastic.co/docs/reference/logstash/plugins/plugins-inputs-file
- Elastic. *Install Elasticsearch with Docker*. https://www.elastic.co/docs/deploy-manage/deploy/self-managed/install-elasticsearch-docker-compose
- Elastic. *Kibana Lens*. https://www.elastic.co/docs/explore-analyze/visualize/lens
- Elastic. *Size your shards*. https://www.elastic.co/docs/deploy-manage/production-guidance/optimize-performance/size-shards
- Git. *Git* [systém pro správu verzí]. https://git-scm.com
- GitHub. *GitHub* [hosting repozitáře]. https://github.com
- JetBrains. *IntelliJ IDEA* [vývojové prostředí, správa repozitáře]. https://www.jetbrains.com/idea/
- Matplotlib. *Matplotlib documentation*. https://matplotlib.org/stable/
- Microsoft. *Visual Studio Code* [editor]. https://code.visualstudio.com
- NumPy. *NumPy documentation*. https://numpy.org/doc/
- Open-Meteo. *Historical Weather API* (licence CC BY 4.0). https://open-meteo.com/en/docs/historical-weather-api
- openpyxl. *openpyxl documentation* [čtení souborů xlsx]. https://openpyxl.readthedocs.io
- OTE, a.s. *Roční zprávy – výsledky denního trhu s elektřinou ČR*. https://www.ote-cr.cz/
- pandas. *pandas documentation*. https://pandas.pydata.org/docs/
- Project Jupyter. *Jupyter Notebook*. https://jupyter.org
- Python Software Foundation. *Python* [jazyk pro přípravu a analýzu dat]. https://www.python.org
- SEMS+. *Portál pro monitoring fotovoltaických elektráren* [zdroj dat FVE, vlastní export].
