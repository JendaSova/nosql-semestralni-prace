# Vizualizace

Dashboard **„FVE, počasí a ceny elektřiny“** (`dashboard.ndjson`) obsahuje 8 vizualizací z editoru Lens, každou
jiného typu. Časový rozsah dashboardu je uložený (1. 11. 2025 00:00 – 1. 11. 2026 00:00 místního času), takže se po
importu zobrazí celý sledovaný rok. Obrázky jsou ve složce `img/`.

| Č. | Název | Typ vizualizace (Lens) | Index | Obrázek |
|---|---|---|---|---|
| 1 | Roční výroba FVE [kWh] | Metric | fve | `img/01_metric_vyroba.png` |
| 2 | Soběstačnost [%] | Gauge (horizontal bullet) | fve | `img/02_gauge_sobestacnost.png` |
| 3 | Měsíční energetická bilance [kWh] | Bar (vertical, unstacked) – **graf** | fve | `img/03_bar_bilance.png` |
| 4 | Denní sluneční záření [kWh/m²] | Area – **graf** | pocasi | `img/04_area_zareni.png` |
| 5 | Denní hodiny podle oblačnosti (ve dne) | Donut – **graf** | pocasi | `img/05_donut_oblacnost.png` |
| 6 | Medián spotové ceny podle hodiny dne [EUR/MWh] | Line – **graf** | ceny | `img/06_line_cena_hodina.png` |
| 7 | Medián spotové ceny podle dne v týdnu a hodiny [EUR/MWh] | **Heatmap** (kategorie × kategorie × metrika) | ceny | `img/07_heatmap_cena.png` |
| 8 | Záporné čtvrthodiny podle měsíce a typu dne | Treemap – **graf** | ceny | `img/08_treemap_zaporne.png` |

Celý dashboard: `img/dashboard_1.png` (horní polovina – FVE a počasí) a `img/dashboard_2.png` (dolní polovina – ceny).

Rozvržení sleduje příběh dat: **1. řada** – co elektrárna vyrobila a jak pokryla spotřebu (FVE), **2. řada** – proč
(sluneční záření a oblačnost), **3. a 4. řada** – jakou hodnotu měla elektřina v době výroby (ceny).

## 1. Roční výroba FVE [kWh] – Metric

**Co ukazuje:** součet denní výroby elektrárny (`sum(vyroba_kwh)`) za zvolené období – za celý rok **8 559,4 kWh**,
tj. asi 1 070 kWh na 1 kWp instalovaného výkonu, což odpovídá běžnému ročnímu výnosu FVE v ČR.

**Jak ji číst:** jedno číslo jako výchozí bod dashboardu. Reaguje na filtry: po kliknutí na měsíc v grafu bilance (3)
ukáže výrobu daného měsíce (např. červenec 1 446 kWh, prosinec 58,6 kWh).

## 2. Soběstačnost [%] – Gauge

**Co ukazuje:** podíl spotřeby domu pokrytý vlastní výrobou, vzorec Lens Formula
`(sum(spotreba_domu_kwh) - sum(nakup_kwh)) / sum(spotreba_domu_kwh) * 100`; stupnice 0–100 (statické hodnoty),
cíl 100 %. Za rok **44,4 %** – necelou polovinu spotřeby si dům vyrobil sám.

**Proč vzorec a ne průměr pole `sobestacnost_pct`:** průměr denních procent by dal všem dnům stejnou váhu, i když
zimní dny mají dvojnásobnou spotřebu. Správný poměr se počítá ze součtů (stejně jako v dotazu 4 pomocí `bucket_script`).

**Jak ji číst:** tmavý pruh je hodnota, svislá čára cíl. S filtrem na měsíc ukáže sezónní rozdíl – červenec 83,7 %,
prosinec 4,3 %.

## 3. Měsíční energetická bilance [kWh] – Bar

**Co ukazuje:** pro každý měsíc čtyři sloupce vedle sebe – výroba, spotřeba domu, nákup ze sítě a přetoky do sítě
(`sum` čtyř polí, osa X `mesic` jako Top 12 values řazené abecedně vzestupně = časově).

**Jak ji číst:** v zimě (listopad–únor) je výroba téměř nulová a nákup se prakticky rovná spotřebě; od března výroba
roste a nákup klesá; od května do srpna výroba převyšuje spotřebu a přebytek odchází do sítě (přetoky jsou povolené
od května 2026, proto do dubna nulové). Spotřeba domu je nejvyšší v zimě (leden 1 539 kWh – vytápění, svícení),
v létě kolem 830–900 kWh. Graf ukazuje hlavní nesoulad domácí FVE: energie je nejvíc tehdy, kdy je jí nejméně potřeba.

## 4. Denní sluneční záření [kWh/m²] – Area

**Co ukazuje:** denní energii globálního slunečního záření na vodorovnou plochu – Formula `sum(zareni_wm2) / 1000`
přes `date_histogram` po dnech. Hodinová hodnota ve W/m² je průměrný výkon za hodinu, takže součet 24 hodnot je
energie za den ve Wh/m²; dělení 1 000 převádí na kWh/m².

**Jak ji číst:** obálka kopíruje výšku Slunce – v prosinci průměrně 0,8 kWh/m² denně, v květnu až červenci kolem
6,3 kWh/m² (maximum 8,4 kWh/m² 29. 5. 2026). Ostré propady mezi sousedními dny jsou oblačné dny; v létě se
střídají jasné a oblačné dny, v zimě převažují dlouhá období s minimem záření. Tvar odpovídá výrobě FVE (korelace
denního záření a výroby r = 0,92, viz notebook).

## 5. Denní hodiny podle oblačnosti (ve dne) – Donut

**Co ukazuje:** podíl hodin v kategoriích oblačnosti (Count podle `kategorie_oblacnosti`), jen pro denní hodiny –
filtr vizualizace `zareni_wm2 > 0` (4 621 z 8 760 hodin). Kategorie vznikly v přípravě dat z `oblacnost_pct`:
jasno ≤ 20 %, polojasno ≤ 50 %, oblačno ≤ 87 %, zataženo > 87 %.

**Jak ji číst:** za rok bylo ve dne zataženo **43,9 %** hodin, jasno 27,9 %, oblačno 14,9 %, polojasno 13,4 %.
Noc je vyřazena, protože oblačnost v noci výrobu FVE neovlivňuje (se zahrnutím noci by zataženo bylo 47,3 %).
S filtrem na zimu (`obdobi : zima`) stoupne podíl zataženo na 61 %, v létě je 32 % – spolu s krátkým dnem
a nízkým Sluncem to vysvětluje nízkou zimní výrobu.

## 6. Medián spotové ceny podle hodiny dne [EUR/MWh] – Line

**Co ukazuje:** medián ceny denního trhu pro každou místní hodinu 0–23 (osa X `hodina`, Top 24 values řazené
vzestupně), zvlášť pro zimní a letní pololetí (Breakdown `obdobi`).

**Jak ji číst:** letní křivka má tvar tzv. **kachní křivky** – ranní špička v 7 h (~152), **minimum ve 13 h
(~49 EUR/MWh)**, kdy v celé Evropě vyrábějí FVE, a **maximum ve 20 h (~197 EUR/MWh)** po západu slunce. Zimní křivka
je plošší (90–137) se špičkami v 7 h a 18 h. Medián je použit místo průměru, protože extrémní čtvrthodiny
(−500 a +692 EUR/MWh) by průměr hodiny výrazně posunuly. Pro domácí FVE: v létě vyrábí nejvíc v nejlevnějších hodinách.

## 7. Medián spotové ceny podle dne v týdnu a hodiny [EUR/MWh] – Heatmap

**Co ukazuje:** mřížku 24 × 7 = 168 buněk. **Osa X:** `hodina` (místní hodina 0–23) jako **Top 24 values**, tj. agregace
`terms` – každá hodina je samostatná kategorie, ne spojitá číselná osa. **Osa Y:** `den_v_tydnu` (keyword `1 po` …
`7 ne`, Top 7 values řazené abecedně = pondělí až neděle). **Metrika buňky:** medián `cena_eur_mwh` všech čtvrthodin
dané hodiny a dne v týdnu za celý rok (každá buňka ~200 čtvrthodin). Paleta: modrá = levné, bílá ≈ 70–104,
červená = drahé (≥ 138 EUR/MWh).

**Jak ji číst:**

- **Víkendová poledne jsou nejlevnější** – v sobotu i v neděli 11–14 h je medián pod 30 EUR/MWh,
  neděle ve 13 h dokonce **1 EUR/MWh** (polovina nedělních polední čtvrthodin měla cenu kolem nuly nebo zápornou).
- **Pracovní dny mají dvě drahé špičky** – ranní 6–8 h (~140–158) a večerní 17–21 h, nejvyšší pondělí v 19 h (**172 EUR/MWh**).
  Polední propad je ve všední dny mírnější (~77–98), protože průmysl odebírá.
- **Víkendová rána jsou levná** (bez ranní špičky – nikdo nejede do práce).

Heatmapa tedy kombinuje dva vlivy na cenu: denní průběh výroby FVE (sloupce) a poptávku podle typu dne (řádky).
Potvrzuje výsledky dotazů 1 a 5 a přidává rozměr, který čárový graf neukáže.

## 8. Záporné čtvrthodiny podle měsíce a typu dne – Treemap

**Co ukazuje:** jen čtvrthodiny se zápornou cenou (filtr vizualizace `zaporna_cena : true`, celkem 1 122) rozdělené
podle měsíce a uvnitř měsíce podle typu dne; plocha obdélníku = podíl na všech záporných čtvrthodinách.

**Jak ji číst:**

- **Duben 34,3 %**, květen 23,0 %, červen 17,1 % – záporné ceny jsou jarní a letní jev (vysoká výroba FVE, nízká
  spotřeba, v dubnu ani netopení, ani chlazení). Prosinec a leden v grafu nejsou vůbec.
- **Duben je výjimečný** – víc záporných čtvrthodin připadá na pracovní dny (16,3 %) než na víkendy (15,2 %);
  přebytek vzniká i ve všední den.
- **Od května do září** jsou záporné ceny téměř výhradně víkendové a sváteční (červen: víkend 15,2 %, pracovní dny 1,9 %;
  od července pracovní dny prakticky žádné).

## Propojení vizualizací

Všechny vizualizace sdílejí časový filtr dashboardu a reagují na filtry vytvořené kliknutím. Příklady:

- klik na sloupec měsíce v grafu bilance (3) vytvoří filtr `mesic: …`, který přepočítá výrobu (1), soběstačnost (2)
  i treemap (8), protože pole `mesic` je ve všech indexech;
- změna časového rozsahu (např. jen červen 2026) přepočítá všech 8 vizualizací najednou, protože všechny tři data views
  používají `@timestamp`.

Dashboard tak odpovídá na otázku z úvodu práce ve třech krocích: *kolik* FVE vyrobila (1–3), *proč* tolik (4–5)
a *kolik ta energie byla na trhu v době výroby* (6–8).
