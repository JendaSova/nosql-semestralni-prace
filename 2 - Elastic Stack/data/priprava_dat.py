#!/usr/bin/env python3
"""
Příprava dat pro 2. část semestrální práce (Elastic Stack) – téma: domácí fotovoltaika,
počasí a spotové ceny elektřiny, období 1. 11. 2025 – 31. 10. 2026.

Vstupy (nejsou součástí repozitáře, viz README – Zdroje dat):
  --sems     složka s měsíčními exporty SEMS+ "Statistická_zpráva_elektrárny_RRRR_MM.xlsx"
             (12 souborů, denní hodnoty FVE; obsahují adresu provozovatele, proto se neukládají)
  --pocasi   CSV z Open-Meteo Historical Weather API (hodinová data, pevný posun GMT+1)
  --ote      roční zprávy OTE "Rocni_zprava_RRRR_V0_trhy_ERD.xlsx" za roky 2025 a 2026
             (list "DT ČR" – výsledky denního trhu v 15minutových periodách)

Výstup (složka --vystup): 6 souborů CSV v kódování UTF-8, 3 kolekce × 2 období
  fve_zima.csv,    fve_leto.csv      – denní energetická bilance FVE
  pocasi_zima.csv, pocasi_leto.csv   – hodinové počasí
  ceny_zima.csv,   ceny_leto.csv     – 15minutové ceny denního trhu
Období: "zima" = 1. 11. 2025 – 30. 4. 2026 (bez povolených přetoků),
        "leto" = 1. 5. 2026 – 31. 10. 2026 (přetoky do sítě povoleny od května 2026).

Společné propojovací sloupce: datum (místní datum Europe/Prague, RRRR-MM-DD) ve všech kolekcích,
cas_utc (ISO 8601 v UTC) u počasí a cen, hodina (místní hodina 0–23) u počasí a cen.

Spuštění:
  python priprava_dat.py --sems <složka> --pocasi <soubor.csv> \
      --ote Rocni_zprava_2025_V0_trhy_ERD.xlsx Rocni_zprava_2026_V0_trhy_ERD.xlsx --vystup .
"""

import argparse
import glob
import os
import re
from datetime import date

import openpyxl
import pandas as pd

TZ = "Europe/Prague"
OD, DO = pd.Timestamp("2025-11-01"), pd.Timestamp("2026-10-31")
HRANICE_LETO = pd.Timestamp("2026-05-01")

# státní svátky ČR v období dat (ovlivňují spotřebu i ceny elektřiny)
SVATKY = {
    date(2025, 11, 17), date(2025, 12, 24), date(2025, 12, 25), date(2025, 12, 26),
    date(2026, 1, 1), date(2026, 4, 3), date(2026, 4, 6), date(2026, 5, 1), date(2026, 5, 8),
    date(2026, 7, 5), date(2026, 7, 6), date(2026, 9, 28), date(2026, 10, 28),
}
DNY = ["1 po", "2 út", "3 st", "4 čt", "5 pá", "6 so", "7 ne"]


def kalendar(df, sloupec_datum):
    """Doplní kategoriální sloupce podle místního data: měsíc, den v týdnu, typ dne, období."""
    d = pd.to_datetime(df[sloupec_datum])
    df["mesic"] = d.dt.strftime("%Y-%m")
    df["den_v_tydnu"] = d.dt.dayofweek.map(lambda i: DNY[i])
    df["typ_dne"] = [
        "svatek" if x.date() in SVATKY else ("vikend" if x.dayofweek >= 5 else "pracovni_den")
        for x in d
    ]
    df["obdobi"] = ["leto" if x >= HRANICE_LETO else "zima" for x in d]
    return df


def cislo(hodnota):
    """SEMS+ ukládá čísla jako text s mezerou jako oddělovačem tisíců ('1 244.30')."""
    if hodnota is None or str(hodnota).strip() in ("", "--"):
        return None
    return float(str(hodnota).replace("\xa0", "").replace(" ", ""))


# ------------------------------------------------------------------ FVE (SEMS+)
UKAZATELE = {
    "Výroba energie(kWh)": "vyroba_kwh",
    "Energie nabíjení(kWh)": "nabijeni_kwh",
    "Vybitá energie(kWh)": "vybijeni_kwh",
    "Energie do sítě(kWh)": "do_site_kwh",
    "Nakoupená energie(kWh)": "nakup_kwh",
}
KAPACITA_BATERIE_KWH = 10


def priprav_fve(slozka):
    radky = []
    for soubor in sorted(glob.glob(os.path.join(slozka, "*.xlsx"))):
        ws = openpyxl.load_workbook(soubor, read_only=True, data_only=True).worksheets[0]
        data = list(ws.iter_rows(values_only=True))
        hlavicka = data[3]  # 'Informace o elektrárně', 'Indikátor', 'Celková hodnota', dny...
        for r in data[4:]:
            if r[1] not in UKAZATELE:
                continue
            for d, v in zip(hlavicka[3:], r[3:]):
                if d:
                    radky.append((pd.to_datetime(d, format="%d/%m/%Y"), UKAZATELE[r[1]], cislo(v)))
    df = (pd.DataFrame(radky, columns=["datum", "ukazatel", "hodnota"])
          .pivot_table(index="datum", columns="ukazatel", values="hodnota")
          .reset_index().sort_values("datum"))
    df = df[(df.datum >= OD) & (df.datum <= DO)].copy()
    if df.datum.duplicated().any() or len(df) != 365:
        raise SystemExit(f"FVE: očekáváno 365 jedinečných dní, nalezeno {len(df)}")

    # Data baterie: SEMS+ hlásí nabíjení/vybíjení většinou 0 a ojediněle fyzikálně nemožné hodnoty
    # (např. 375 kWh nabíjení za den, kdy se vyrobilo 22 kWh). Takové hodnoty se nahradí prázdnou
    # hodnotou a den se označí příznakem baterie_anomalie.
    anomalie = (df.nabijeni_kwh > df.vyroba_kwh + df.nakup_kwh) | (df.vybijeni_kwh > 2 * KAPACITA_BATERIE_KWH)
    df["baterie_anomalie"] = anomalie
    df.loc[anomalie, ["nabijeni_kwh", "vybijeni_kwh"]] = None

    # odvozené ukazatele energetické bilance domu (bez vlivu baterie, jejíž data nejsou spolehlivá)
    df["vlastni_spotreba_vyroby_kwh"] = (df.vyroba_kwh - df.do_site_kwh).clip(lower=0)
    df["spotreba_domu_kwh"] = df.vlastni_spotreba_vyroby_kwh + df.nakup_kwh
    df["sobestacnost_pct"] = (100 * df.vlastni_spotreba_vyroby_kwh / df.spotreba_domu_kwh).where(df.spotreba_domu_kwh > 0)

    df["elektrarna"] = "FVE Voltuš"
    df["obec"] = "Rožmitál pod Třemšínem"
    df["vykon_kwp"] = 8.0
    df["datum"] = df.datum.dt.strftime("%Y-%m-%d")
    df = kalendar(df, "datum")
    sloupce = ["datum", "mesic", "den_v_tydnu", "typ_dne", "obdobi", "elektrarna", "obec", "vykon_kwp",
               "vyroba_kwh", "do_site_kwh", "nakup_kwh", "nabijeni_kwh", "vybijeni_kwh", "baterie_anomalie",
               "vlastni_spotreba_vyroby_kwh", "spotreba_domu_kwh", "sobestacnost_pct"]
    return df[sloupce].round(2)


# ------------------------------------------------------------------ počasí (Open-Meteo)
POCASI = {
    "temperature_2m (°C)": "teplota_c",
    "cloud_cover (%)": "oblacnost_pct",
    "shortwave_radiation (W/m²)": "zareni_wm2",
    "direct_radiation (W/m²)": "zareni_prime_wm2",
    "diffuse_radiation (W/m²)": "zareni_rozptylene_wm2",
    "sunshine_duration (s)": "slunecni_svit_s",
    "precipitation (mm)": "srazky_mm",
    "snowfall (cm)": "snih_cm",
    "wind_speed_10m (km/h)": "vitr_kmh",
}


def kategorie_oblacnosti(p):
    if p <= 20:
        return "jasno"
    if p <= 50:
        return "polojasno"
    if p <= 87:
        return "oblacno"
    return "zatazeno"


def priprav_pocasi(soubor):
    meta = pd.read_csv(soubor, nrows=1)
    posun_s = int(meta.utc_offset_seconds.iloc[0])  # Open-Meteo vrací celé období v pevném posunu (GMT+1)
    df = pd.read_csv(soubor, skiprows=3).rename(columns=POCASI)
    utc = pd.to_datetime(df.pop("time")) - pd.Timedelta(seconds=posun_s)
    df["cas_utc"] = utc.dt.tz_localize("UTC")
    mistni = df.cas_utc.dt.tz_convert(TZ)
    df["datum"] = mistni.dt.strftime("%Y-%m-%d")
    df["hodina"] = mistni.dt.hour
    df["cas_mistni"] = mistni.map(lambda t: t.isoformat())
    df["cas_utc"] = df.cas_utc.dt.strftime("%Y-%m-%dT%H:%M:%SZ")
    df["slunecni_svit_min"] = (df.pop("slunecni_svit_s") / 60).round(1)
    df["kategorie_oblacnosti"] = df.oblacnost_pct.map(kategorie_oblacnosti)
    df = df[(pd.to_datetime(df.datum) >= OD) & (pd.to_datetime(df.datum) <= DO)].copy()
    df = kalendar(df, "datum")
    sloupce = ["cas_utc", "cas_mistni", "datum", "hodina", "mesic", "den_v_tydnu", "typ_dne", "obdobi",
               "teplota_c", "oblacnost_pct", "kategorie_oblacnosti", "zareni_wm2", "zareni_prime_wm2",
               "zareni_rozptylene_wm2", "slunecni_svit_min", "srazky_mm", "snih_cm", "vitr_kmh"]
    return df[sloupce]


# ------------------------------------------------------------------ ceny (OTE, denní trh)
OTE_SLOUPCE = ["den", "perioda", "interval", "cena_eur_mwh", "mnozstvi_mwh", "nakup_mwh", "prodej_mwh",
               "saldo_mwh", "export_mwh", "import_mwh", "cena_czk_mwh", "kurz_czk_eur", "castka_eur"]


def priprav_ceny(soubory):
    casti = []
    for soubor in soubory:
        ws = openpyxl.load_workbook(soubor, read_only=True, data_only=True)["DT ČR"]
        radky = [r[:13] for i, r in enumerate(ws.iter_rows(values_only=True)) if i >= 6 and r[0] is not None]
        casti.append(pd.DataFrame(radky, columns=OTE_SLOUPCE))
    df = pd.concat(casti, ignore_index=True)
    for c in OTE_SLOUPCE[3:]:
        df[c] = pd.to_numeric(df[c], errors="coerce")
    df = df[df.cena_eur_mwh.notna()].copy()          # budoucí dny v roční zprávě jsou prázdné
    df["den"] = pd.to_datetime(df.den)
    df = df[(df.den >= OD) & (df.den <= DO)].copy()
    df["perioda"] = df.perioda.astype(int)

    # Perioda n = n-tá čtvrthodina od místní půlnoci. Ve dnech změny času má den 92 nebo 100 period,
    # proto se čas počítá od půlnoci převedené na UTC (místní "hodina" 2:00 se 25. 10. opakuje).
    pulnoc_utc = df.den.dt.tz_localize(TZ).dt.tz_convert("UTC")
    utc = pulnoc_utc + pd.to_timedelta((df.perioda - 1) * 15, unit="min")
    mistni = utc.dt.tz_convert(TZ)
    df["cas_utc"] = utc.dt.strftime("%Y-%m-%dT%H:%M:%SZ")
    df["cas_mistni"] = mistni.map(lambda t: t.isoformat())
    df["datum"] = df.den.dt.strftime("%Y-%m-%d")
    df["hodina"] = mistni.dt.hour
    # pásma podle definice OTE: peak 8:00–20:00, offpeak ostatní hodiny
    df["pasmo"] = ["peak" if 8 <= h < 20 else "offpeak" for h in df.hodina]
    df["zaporna_cena"] = df.cena_eur_mwh < 0
    df = df.rename(columns={"perioda": "ctvrthodina"})
    df = kalendar(df, "datum")
    sloupce = ["cas_utc", "cas_mistni", "datum", "hodina", "ctvrthodina", "interval", "mesic", "den_v_tydnu",
               "typ_dne", "obdobi", "pasmo", "cena_eur_mwh", "cena_czk_mwh", "kurz_czk_eur", "zaporna_cena",
               "mnozstvi_mwh", "nakup_mwh", "prodej_mwh", "saldo_mwh", "export_mwh", "import_mwh"]
    if df.cas_utc.duplicated().any():
        raise SystemExit("Ceny: duplicitní časové značky")
    return df[sloupce].round(3)


def uloz(df, nazev, vystup):
    # logické hodnoty jako "true"/"false" (filtr csv v Logstashi je převede na boolean)
    for c in df.columns:
        if df[c].dtype == bool:
            df[c] = df[c].map({True: "true", False: "false"})
    for obdobi in ("zima", "leto"):
        cast = df[df.obdobi == obdobi]
        cesta = os.path.join(vystup, f"{nazev}_{obdobi}.csv")
        cast.to_csv(cesta, index=False, encoding="utf-8", lineterminator="\n")
        print(f"{os.path.basename(cesta):18} {len(cast):6d} záznamů  {os.path.getsize(cesta) / 1e6:5.2f} MB")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--sems", required=True)
    ap.add_argument("--pocasi", required=True)
    ap.add_argument("--ote", required=True, nargs="+")
    ap.add_argument("--vystup", default=".")
    a = ap.parse_args()
    os.makedirs(a.vystup, exist_ok=True)
    uloz(priprav_fve(a.sems), "fve", a.vystup)
    uloz(priprav_pocasi(a.pocasi), "pocasi", a.vystup)
    uloz(priprav_ceny(a.ote), "ceny", a.vystup)


if __name__ == "__main__":
    main()
