# Tvorba vizualizací

Všechny vizualizace jsou vytvořené v editoru **Lens** v Kibaně 9.6.0 (legacy editory nebyly potřeba). Vizualizace
jsou uložené přímo v panelech dashboardu („by value“), nikoli jako samostatné objekty knihovny – export proto
obsahuje jen dashboard a 3 data views.

## Příprava

1. **Úpravy dat před importem** (`data/priprava_dat.py`, podrobně README – Provedené úpravy dat): kategorie
   z místního času (`mesic` ve tvaru `RRRR-MM`, `den_v_tydnu` s číselnou předponou `1 po` … `7 ne`, `typ_dne`,
   `obdobi`, `pasmo`, `kategorie_oblacnosti`, `zaporna_cena`) a odvozené ukazatele FVE (`spotreba_domu_kwh`).
   Bez nich by v Lens nešlo udělat heatmapu den × hodina v českém čase ani řadit měsíce a dny správně.
2. **Data views** (Stack Management → Data Views → Create data view): `fve`, `pocasi`, `ceny`; index pattern
   = název indexu, časové pole `@timestamp`.
3. **Dashboard** (Dashboards → Create dashboard), časový rozsah *Custom range* → *Absolute*
   1. 11. 2025 00:00 – 1. 11. 2026 00:00, uložený volbou **Store time with dashboard**.
4. Každá vizualizace: **Add → Visualization**, výběr data view a typu grafu, nastavení dimenzí v pravém panelu,
   **Save and return**; titulek panelu přes ⋮ → **Settings → Title** (u Metric a Gauge je titulek název metriky).

## Nastavení jednotlivých vizualizací

| Č. | Typ | Data view | Dimenze | Dodatečné úpravy |
|---|---|---|---|---|
| 1 | Metric | fve | Primary metric: Sum `vyroba_kwh`, název „Roční výroba FVE [kWh]“ | – |
| 2 | Gauge | fve | Metric: **Formula** `(sum(spotreba_domu_kwh) - sum(nakup_kwh)) / sum(spotreba_domu_kwh) * 100`; Minimum: Static value 0; Maximum: Static value 100; Goal: Static value 100 | správný poměr ze součtů místo průměru denních procent |
| 3 | Bar (unstacked) | fve | Horizontal: Top values `mesic`, 12 hodnot, **Rank by Alphabetical, Ascending**; Vertical: Sum `vyroba_kwh`, `spotreba_domu_kwh`, `nakup_kwh`, `do_site_kwh` | řazení podle metriky (výchozí) změněno na abecední = časové; sloupce vedle sebe (Unstacked); název osy Y „kWh“ |
| 4 | Area | pocasi | Horizontal: Date histogram `@timestamp`, interval 1 den; Vertical: **Formula** `sum(zareni_wm2) / 1000`, formát Number 1 desetinné místo | převod W/m² (hodinový průměr) na kWh/m² za den |
| 5 | Donut | pocasi | Slice by: Top values `kategorie_oblacnosti` (4); Metric: Count; zobrazení procent | **filtr vizualizace** (KQL) `zareni_wm2 > 0` – jen denní hodiny; vnější prstenec podle `obdobi` byl vyzkoušen a vynechán (nepřehledný) |
| 6 | Line | ceny | Horizontal: Top values `hodina`, 24 hodnot, Alphabetical Ascending, bez „Other“; Vertical: **Median** `cena_eur_mwh`; Breakdown: Top values `obdobi` (2) | medián místo průměru kvůli extrémním cenám; název osy X „Hodina (místní čas)“ |
| 7 | Heatmap | ceny | Horizontal: Top values `hodina` (24, Alphabetical Ascending, bez „Other“); Vertical: Top values `den_v_tydnu` (7, Alphabetical Ascending); Cell value: **Median** `cena_eur_mwh` | paleta modrá (levné) → červená (drahé); `hodina` jako Top values = 24 kategorií (agregace `terms`), ne číselná osa |
| 8 | Treemap | ceny | Group by: Top values `mesic` (12), Top values `typ_dne` (3); Metric: Count | **filtr vizualizace** (KQL) `zaporna_cena : true` – jen záporné ceny; zobrazení procent |

## Postřehy z tvorby

- **Řazení kategorií:** Lens u Top values ve výchozím stavu řadí podle metriky sestupně – měsíce i hodiny pak byly
  seřazené podle hodnoty (červenec první, poledne poslední). Řešením je *Rank by: Alphabetical, Ascending*. Funguje
  díky formátu dat: `RRRR-MM` a `1 po` … `7 ne` se abecedně řadí stejně jako časově, číselné pole `hodina` se řadí podle
  hodnoty klíče (0–23).
- **Časový rozsah:** výchozí relativní rozsah („Last 15 minutes“, „This year“) data nezobrazí nebo zobrazí jen část
  (s „This year“ chyběl listopad a prosinec 2025 a výroba vycházela 8 430 místo 8 559 kWh). Proto je na dashboardu
  pevný absolutní rozsah uložený s dashboardem.
- **Filtr z kliknutí:** kliknutí na sloupec nebo buňku přidá filtr pro celý dashboard (např. `mesic: 2026-02`) –
  to je záměrné propojení vizualizací; filtr se ruší křížkem u štítku pod vyhledávacím polem.
- **Formula vs. metrika:** u Gauge se minimum a maximum zadává jako samostatné dimenze (Static value), ne ve vzorci.
- Kontrola správnosti: výsledky vizualizací byly porovnány s dotazy a notebookem – výroba 8 559,4 kWh (notebook),
  soběstačnost 44,4 % (součty z dotazu 4), počty záporných čtvrthodin v treemap (dotaz 3: duben 385, květen 258, červen 192).

## Export a automatický import

1. Stack Management → **Saved Objects** → zaškrtnout dashboard „FVE, počasí a ceny elektřiny“ → **Export**
   se zapnutým **Include related objects** (přibalí 3 data views) → soubor uložen jako `results/dashboard.ndjson`
   (4 objekty, `missingRefCount: 0`).
2. Při `docker compose up -d` služba `dashboard-import` zavolá pro každý `results/*.ndjson`
   `POST /api/saved_objects/_import?overwrite=true` s hlavičkou `kbn-xsrf: true`. Objekty mají v exportu pevná ID,
   takže `overwrite=true` při opakovaném startu přepíše stejný dashboard a nevzniknou kopie.
3. Obrázky vizualizací jsou ve složce `img/` (výřez obrazovky jednotlivých panelů po zvětšení přes ⋮ → Maximize).
