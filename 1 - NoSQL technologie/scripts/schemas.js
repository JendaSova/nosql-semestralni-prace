// Validační schémata ($jsonSchema) kolekcí databáze pid.
// Načítá je init-cluster.js příkazem load(); proměnná je uložena do globalThis,
// aby byla po load() viditelná i ve volajícím skriptu.
//
// Typy čísel: mongoimport ukládá celá čísla z JSON jako int (případně long),
// desetinná čísla jako double, proto číselná pole povolují více typů BSON.

const INT = ["int", "long"];
const NUM = ["double", "int", "long"];

globalThis.PID_SCHEMAS = {
  // ---------- zastávky (stops.txt) ----------
  stops: {
    bsonType: "object",
    title: "Zastávka, nástupiště nebo uzel PID",
    required: ["_id", "location", "location_type", "wheelchair_boarding"],
    properties: {
      _id: { bsonType: "string", minLength: 1, description: "stop_id z GTFS, např. U1Z1P" },
      name: { bsonType: "string", minLength: 1 },
      location: {
        bsonType: "object",
        required: ["type", "coordinates"],
        properties: {
          type: { enum: ["Point"] },
          // GeoJSON: [zeměpisná délka, zeměpisná šířka]; rozsah pokrývá Česko a příhraničí
          coordinates: {
            bsonType: "array",
            minItems: 2,
            maxItems: 2,
            items: [
              { bsonType: NUM, minimum: 11.5, maximum: 19.5, description: "délka (lon)" },
              { bsonType: NUM, minimum: 48.0, maximum: 51.5, description: "šířka (lat)" },
            ],
          },
        },
      },
      zone_id: { bsonType: "string", description: "tarifní pásmo, i více pásem oddělených čárkou" },
      zones: {
        bsonType: "array",
        minItems: 1,
        uniqueItems: true,
        items: { bsonType: "string", pattern: "^(P|B|[0-9]+)$" },
      },
      zone_region_type: { bsonType: INT, minimum: 0, maximum: 5 },
      // 0 zastávka/nástupiště, 1 stanice, 2 vstup/výstup, 3 obecný uzel, 4 nástupní plocha
      location_type: { bsonType: INT, enum: [0, 1, 2, 3, 4] },
      parent_station: { bsonType: "string" },
      // 0 bez informace, 1 bezbariérová, 2 není bezbariérová
      wheelchair_boarding: { bsonType: INT, enum: [0, 1, 2] },
      platform_code: { bsonType: "string" },
      asw: {
        bsonType: "object",
        required: ["node_id"],
        properties: {
          node_id: { bsonType: INT, minimum: 1 },
          stop_id: { bsonType: INT, minimum: 1 },
        },
      },
    },
  },

  // ---------- linky (routes.txt + route_sub_agencies.txt) ----------
  routes: {
    bsonType: "object",
    title: "Linka PID",
    required: ["_id", "short_name", "route_type", "mode", "is_night", "is_regional",
               "is_substitute_transport", "sub_agencies"],
    properties: {
      _id: { bsonType: "string", pattern: "^L[0-9]+$", description: "route_id, např. L22" },
      short_name: { bsonType: "string", minLength: 1 },
      long_name: { bsonType: "string" },
      // kódy GTFS: 0 tramvaj, 1 metro, 2 vlak, 3 autobus, 4 přívoz, 7 lanovka, 11 trolejbus
      route_type: { bsonType: INT, enum: [0, 1, 2, 3, 4, 7, 11] },
      mode: { enum: ["tramvaj", "metro", "vlak", "autobus", "přívoz", "lanovka", "trolejbus"] },
      color: { bsonType: "string", pattern: "^[0-9A-F]{6}$" },
      is_night: { bsonType: "bool" },
      is_regional: { bsonType: "bool" },
      is_substitute_transport: { bsonType: "bool" },
      sub_agencies: {
        bsonType: "array",
        minItems: 1,
        items: {
          bsonType: "object",
          required: ["sub_agency_id", "name"],
          properties: {
            sub_agency_id: { bsonType: INT, minimum: 1 },
            name: { bsonType: "string", minLength: 1 },
            licence_number: { bsonType: "string" },
          },
        },
      },
    },
  },

  // ---------- spoje (trips.txt + vnořené stop_times.txt + dny provozu z kalendáře) ----------
  trips: {
    bsonType: "object",
    title: "Spoj PID s vnořenými zastaveními",
    required: ["_id", "route_id", "service_id", "service_dates", "headsign", "direction_id",
               "wheelchair_accessible", "bikes_allowed", "exceptional", "stop_times"],
    properties: {
      _id: { bsonType: "string", minLength: 1, description: "trip_id z GTFS" },
      route_id: { bsonType: "string", pattern: "^L[0-9]+$" },
      service_id: { bsonType: "string", minLength: 1 },
      service_dates: {
        bsonType: "array",
        uniqueItems: true,
        items: { bsonType: "date" },
        description: "konkrétní dny provozu v období platnosti dat (může být prázdné)",
      },
      headsign: { bsonType: "string", minLength: 1 },
      direction_id: { bsonType: INT, enum: [0, 1] },
      block_id: { bsonType: "string" },
      shape_id: { bsonType: "string" },
      wheelchair_accessible: { bsonType: INT, enum: [0, 1, 2] },
      bikes_allowed: { bsonType: INT, enum: [0, 1, 2] },
      exceptional: { bsonType: "bool" },
      sub_agency_id: { bsonType: INT, minimum: 1 },
      stop_times: {
        bsonType: "array",
        minItems: 2,
        items: {
          bsonType: "object",
          required: ["seq", "stop_id", "arr", "dep", "arr_s", "dep_s", "pickup_type", "drop_off_type"],
          properties: {
            seq: { bsonType: INT, minimum: 1 },
            stop_id: { bsonType: "string", minLength: 1 },
            // GTFS čas může přesáhnout 24 hodin (spoj začal před půlnocí)
            arr: { bsonType: "string", pattern: "^[0-9]{2}:[0-5][0-9]:[0-5][0-9]$" },
            dep: { bsonType: "string", pattern: "^[0-9]{2}:[0-5][0-9]:[0-5][0-9]$" },
            arr_s: { bsonType: INT, minimum: 0, maximum: 172800 },
            dep_s: { bsonType: INT, minimum: 0, maximum: 172800 },
            dist_km: { bsonType: NUM, minimum: 0 },
            // 0 pravidelně, 1 nezastavuje, 2 po telefonické dohodě, 3 na znamení / po dohodě s řidičem
            pickup_type: { bsonType: INT, enum: [0, 1, 2, 3] },
            drop_off_type: { bsonType: INT, enum: [0, 1, 2, 3] },
            stop_headsign: { bsonType: "string" },
            trip_operation_type: { bsonType: INT, minimum: 1 },
          },
        },
      },
    },
  },
};
