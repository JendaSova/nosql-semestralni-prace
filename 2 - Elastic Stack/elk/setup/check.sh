#!/bin/bash
# Kontrola stavu Elastic Stacku a rozložení dat (_cat/indices, _cat/shards, _cat/allocation):
#   docker compose run --rm --entrypoint bash setup /setup/check.sh
# (jednorázový kontejner z obrazu služby setup, připojený do sítě fve-elk, se po skončení smaže)
set -uo pipefail
ES="http://elasticsearch:9200"
q() { echo; echo "===== GET $1"; curl -s -u "elastic:${ELASTIC_PASSWORD}" "${ES}$1"; echo; }
q "/_cluster/health?pretty"
q "/_cat/indices/fve,pocasi,ceny?v&s=index&h=health,status,index,pri,rep,docs.count,store.size,pri.store.size"
q "/_cat/shards/fve,pocasi,ceny?v&s=index,prirep&h=index,shard,prirep,state,docs,store,node,unassigned.reason"
q "/_cat/allocation?v"
# které shardy nejsou přiřazené (všechny indexy včetně systémových) a proč
echo; echo "===== GET /_cat/shards (jen UNASSIGNED)"
curl -s -u "elastic:${ELASTIC_PASSWORD}" "${ES}/_cat/shards?v&h=index,shard,prirep,state,unassigned.reason" | grep -E "^index|UNASSIGNED"
echo; echo "===== GET /_cluster/allocation/explain (replika indexu ceny)"
curl -s -u "elastic:${ELASTIC_PASSWORD}" -H "Content-Type: application/json" "${ES}/_cluster/allocation/explain?pretty&filter_path=index,shard,primary,current_state,unassigned_info.reason,allocate_explanation,node_allocation_decisions.deciders" -d '{"index": "ceny", "shard": 0, "primary": false}'; echo
# šablony nahrané Logstashem (API přijímá jen jeden název nebo zástupný znak)
for t in fve pocasi ceny; do
  q "/_index_template/${t}?filter_path=index_templates.name,index_templates.index_template.index_patterns,index_templates.index_template.priority,index_templates.index_template.template.settings"
done
