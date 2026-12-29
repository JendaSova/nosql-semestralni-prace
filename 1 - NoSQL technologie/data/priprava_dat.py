#!/usr/bin/env python3
"""
Příprava dat pro 1. část semestrální práce (MongoDB).

Vstup:  jízdní řády PID ve formátu GTFS (soubor PID_GTFS.zip),
        zdroj https://data.pid.cz/PID_GTFS.zip, licence CC BY 4.0 (ROPID).
Výstup: tři soubory JSON Lines komprimované gzipem, připravené pro mongoimport:
        stops.jsonl.gz   – zastávky (stops.txt)
        routes.jsonl.gz  – linky (routes.txt + route_sub_agencies.txt)
        trips.jsonl.gz   – spoje (trips.txt + vnořené stop_times.txt
                           + platnost z calendar.txt a calendar_dates.txt)

Skript je deterministický: stejný vstupní ZIP dává bajtově stejné výstupy
(záznamy jsou seřazené podle _id, gzip se zapisuje s mtime=0).

Spuštění (ze složky data):
    python priprava_dat.py PID_GTFS.zip .
"""

import argparse
import datetime as dt
import gzip
import io
import json
import zipfile
from pathlib import Path

import pandas as pd

DNY = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]

# GTFS route_type -> čitelný název druhu dopravy (podle specifikace GTFS)
DRUH_DOPRAVY = {
    0: "tramvaj",
    1: "metro",
    2: "vlak",
    3: "autobus",
    4: "přívoz",
    7: "lanovka",
    11: "trolejbus",
}


def nacti(zf: zipfile.ZipFile, nazev: str) -> pd.DataFrame:
    """Načte soubor GTFS jako tabulku řetězců (prázdné hodnoty = '')."""
    with zf.open(nazev) as f:
        return pd.read_csv(f, dtype=str, encoding="utf-8-sig", keep_default_na=False)


def cislo(hodnota, typ=int):
    """Převede řetězec na číslo, prázdný řetězec na None."""
    return typ(hodnota) if hodnota != "" else None


def cas_na_sekundy(cas: str) -> int:
    """GTFS čas 'HH:MM:SS' -> sekundy od půlnoci provozního dne.
    Hodiny mohou být >= 24 (spoj začal před půlnocí), proto nejde o typ date."""
    h, m, s = (int(x) for x in cas.split(":"))
    return h * 3600 + m * 60 + s


def datum_json(d: dt.date) -> dict:
    """Datum jako Extended JSON, aby jej mongoimport uložil jako typ date."""
    return {"$date": f"{d.isoformat()}T00:00:00Z"}


def zapis_jsonl_gz(cesta: Path, zaznamy) -> int:
    """Zapíše záznamy jako JSON Lines do gzipu s pevným mtime (deterministický výstup)."""
    pocet = 0
    with open(cesta, "wb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0) as gz:
            with io.TextIOWrapper(gz, encoding="utf-8", newline="\n") as out:
                for z in zaznamy:
                    out.write(json.dumps(z, ensure_ascii=False, separators=(",", ":")))
                    out.write("\n")
                    pocet += 1
    return pocet


def priprav_stops(zf):
    stops = nacti(zf, "stops.txt").sort_values("stop_id")
    for r in stops.itertuples(index=False):
        doc = {
            "_id": r.stop_id,
            # obecné uzly (location_type 3) nemají v PID název
            "name": r.stop_name or None,
            # GeoJSON: pořadí souřadnic je [délka, šířka] = [lon, lat]
            "location": {"type": "Point", "coordinates": [float(r.stop_lon), float(r.stop_lat)]},
            "zone_id": r.zone_id or None,
            # zone_id může obsahovat více pásem oddělených čárkou (např. "P,0"),
            # "-" znamená zastávku mimo tarif PID; pole zones usnadní $unwind podle pásem
            "zones": [z for z in r.zone_id.split(",") if z and z != "-"] or None,
            "zone_region_type": cislo(r.zone_region_type),
            "location_type": int(r.location_type or 0),
            "parent_station": r.parent_station or None,
            "wheelchair_boarding": int(r.wheelchair_boarding or 0),
            "platform_code": r.platform_code or None,
        }
        # číslo uzlu a označníku v systému ASW JŘ mají jen skutečné zastávky PID,
        # technické body (např. železniční body bez zastavení) je nemají
        if r.asw_node_id:
            doc["asw"] = {"node_id": int(r.asw_node_id)}
            if r.asw_stop_id:
                doc["asw"]["stop_id"] = int(r.asw_stop_id)
        yield {k: v for k, v in doc.items() if v is not None}


def priprav_routes(zf):
    routes = nacti(zf, "routes.txt").sort_values("route_id")
    sub = nacti(zf, "route_sub_agencies.txt")
    sub_podle_linky = {
        rid: [
            {
                "sub_agency_id": int(s.sub_agency_id),
                "name": s.sub_agency_name,
            }
            | ({"licence_number": s.route_licence_number} if s.route_licence_number else {})
            for s in g.sort_values("sub_agency_id").itertuples(index=False)
        ]
        for rid, g in sub.groupby("route_id")
    }
    for r in routes.itertuples(index=False):
        rt = int(r.route_type)
        doc = {
            "_id": r.route_id,
            "short_name": r.route_short_name,
            "long_name": r.route_long_name or None,
            "route_type": rt,
            "mode": DRUH_DOPRAVY.get(rt, "jiné"),
            "color": r.route_color,
            "is_night": r.is_night == "1",
            "is_regional": r.is_regional == "1",
            "is_substitute_transport": r.is_substitute_transport == "1",
            "sub_agencies": sub_podle_linky.get(r.route_id, []),
        }
        yield {k: v for k, v in doc.items() if v is not None}


def aktivni_dny(zf):
    """Pro každý service_id vrátí seznam konkrétních dnů provozu v období platnosti feedu.
    Rozpadá týdenní vzor z calendar.txt a výjimky z calendar_dates.txt na konkrétní data."""
    feed = nacti(zf, "feed_info.txt").iloc[0]
    od = dt.datetime.strptime(feed.feed_start_date, "%Y%m%d").date()
    do = dt.datetime.strptime(feed.feed_end_date, "%Y%m%d").date()
    cal = nacti(zf, "calendar.txt")
    cd = nacti(zf, "calendar_dates.txt")

    dny = {}
    for r in cal.itertuples(index=False):
        start = max(od, dt.datetime.strptime(r.start_date, "%Y%m%d").date())
        end = min(do, dt.datetime.strptime(r.end_date, "%Y%m%d").date())
        mnozina = set()
        d = start
        while d <= end:
            if getattr(r, DNY[d.weekday()]) == "1":
                mnozina.add(d)
            d += dt.timedelta(days=1)
        dny[r.service_id] = mnozina
    for r in cd.itertuples(index=False):
        d = dt.datetime.strptime(r.date, "%Y%m%d").date()
        if not (od <= d <= do):
            continue
        mnozina = dny.setdefault(r.service_id, set())
        if r.exception_type == "1":
            mnozina.add(d)
        elif r.exception_type == "2":
            mnozina.discard(d)
    return dny, od, do


def priprav_trips(zf):
    trips = nacti(zf, "trips.txt").sort_values("trip_id")
    st = nacti(zf, "stop_times.txt")
    st["stop_sequence"] = st["stop_sequence"].astype(int)
    st = st.sort_values(["trip_id", "stop_sequence"])
    dny, _, _ = aktivni_dny(zf)

    zastaveni = {}
    for trip_id, g in st.groupby("trip_id", sort=False):
        seznam = []
        for s in g.itertuples(index=False):
            z = {
                "seq": s.stop_sequence,
                "stop_id": s.stop_id,
                "arr": s.arrival_time,
                "dep": s.departure_time,
                "arr_s": cas_na_sekundy(s.arrival_time),
                "dep_s": cas_na_sekundy(s.departure_time),
                "dist_km": round(float(s.shape_dist_traveled), 3) if s.shape_dist_traveled else None,
                "pickup_type": int(s.pickup_type or 0),
                "drop_off_type": int(s.drop_off_type or 0),
            }
            if s.stop_headsign:
                z["stop_headsign"] = s.stop_headsign
            if s.trip_operation_type:
                z["trip_operation_type"] = int(s.trip_operation_type)
            seznam.append({k: v for k, v in z.items() if v is not None})
        zastaveni[trip_id] = seznam

    for t in trips.itertuples(index=False):
        doc = {
            "_id": t.trip_id,
            "route_id": t.route_id,
            "service_id": t.service_id,
            "service_dates": [datum_json(d) for d in sorted(dny.get(t.service_id, set()))],
            "headsign": t.trip_headsign,
            "direction_id": int(t.direction_id),
            "block_id": t.block_id or None,
            "shape_id": t.shape_id or None,
            "wheelchair_accessible": int(t.wheelchair_accessible or 0),
            "bikes_allowed": int(t.bikes_allowed or 0),
            "exceptional": t.exceptional == "1",
            "sub_agency_id": cislo(t.sub_agency_id),
            "stop_times": zastaveni.get(t.trip_id, []),
        }
        yield {k: v for k, v in doc.items() if v is not None}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("gtfs_zip", type=Path, help="cesta k PID_GTFS.zip")
    ap.add_argument("vystup", type=Path, help="adresář pro výstupní soubory")
    a = ap.parse_args()
    a.vystup.mkdir(parents=True, exist_ok=True)

    with zipfile.ZipFile(a.gtfs_zip) as zf:
        for nazev, gen in (
            ("stops.jsonl.gz", priprav_stops),
            ("routes.jsonl.gz", priprav_routes),
            ("trips.jsonl.gz", priprav_trips),
        ):
            cesta = a.vystup / nazev
            n = zapis_jsonl_gz(cesta, gen(zf))
            print(f"{nazev:18} {n:7d} záznamů  {cesta.stat().st_size / 1e6:6.1f} MB")


if __name__ == "__main__":
    main()
