#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'
load '../helpers/alb'
load '../helpers/lease'

DOMAIN="api.dev.spin.example.com"
SERVICE_ID="4f3fc1da-10bf-47e7-8dd8-b9febc3ddea1"
INGRESS="k-8-s-spin-public-$SERVICE_ID-public"
SNAPSHOT="exposer-$SERVICE_ID-last-successfully-applied"
NS=nullplatform
NRN="organization=1:account=2:namespace=3:application=4"
DISPUTES_ACTION='{"type":"forward","forwardConfig":{"targetGroups":[{"serviceName":"d-1804970690-217383430","servicePort":8080,"weight":80},{"serviceName":"d-1804970690-217383999","servicePort":8080,"weight":20}]}}'

setup() {
  setup_common
  export SERVICE_PATH="$TEST_TMP/service"
  export K8S_NAMESPACE="$NS"
  export VERIFY_SCOPE=all
  export VISIBILITY="internet-facing"
  export ALB_RECONCILIATION_ENABLED="true"
  export LAST_SUCCESSFULLY_APPLIED_ACTION="save"
  export ACTION="rebuild"
  export LEASE_TOKEN=3
  export TEMPLATE="$REPO_ROOT/templates/empty.yaml.tpl"
  alb_setup
  lease_setup
  lease_is action-7 "$LEASE_NOW" 3
  STEP="$REPO_ROOT/scripts/rebuild_ingress"
  VERIFY="$REPO_ROOT/scripts/verify_ingress_reconciliation"
  BUILD_CONTEXT="$REPO_ROOT/scripts/build_service_context"
  LAST_SUCCESSFULLY_APPLIED="$REPO_ROOT/scripts/last_successfully_applied"
  UPDATE_SERVICE="$REPO_ROOT/scripts/update_service"
  OUTPUT_DIR="$SERVICE_PATH/output/spin-public-$SERVICE_ID/rebuild-ingress-action-7"
  REBUILT_FILE="$OUTPUT_DIR/ingress-$SERVICE_ID-rebuilt.json"
  context '[{"path": "/orders", "scope": "orders"}, {"path": "/disputes", "scope": "disputes"}]'
}

context() {
  export CONTEXT
  CONTEXT=$(jq -n --arg domain "$DOMAIN" --arg service_id "$SERVICE_ID" --arg nrn "$NRN" --argjson rules "$1" '{
    id: "action-7", slug: "rebuild-ingress", type: "custom",
    entity_nrn: $nrn,
    service: {id: $service_id, slug: "spin-public", attributes: {domain: $domain, visibility: "internet-facing", rules: $rules}},
    link: null,
    tags: {organization: "kwik-e-mart"},
    parameters: {}
  }')
}

link() {
  local slug="$1" status="$2" scope_id="$3" path="$4"
  shift 4
  jq -nc --arg slug "$slug" --arg status "$status" --arg nrn "$NRN:scope=$scope_id" --arg path "$path" '{
    id: "link-\($slug)", slug: $slug, status: $status, entity_nrn: $nrn,
    attributes: ({path: $path} + (if $ARGS.positional == [] then {} else {additional_paths: $ARGS.positional} end))
  }' --args "$@"
}

links_page() {
  local offset="$1"
  shift
  jq -n '{paging: {offset: 0, limit: 200}, results: ($ARGS.positional | map(fromjson))}' --args "$@" > "$TEST_TMP/links-$offset.json"
  mock_on np "link list --nrn organization=1:account=2 --show-descendants --service-id $SERVICE_ID --limit 200 --offset $offset --format json" --stdout-file "$TEST_TMP/links-$offset.json"
}

scope() {
  mock_on np "scope read --id $1 --format json" --stdout "{\"id\": $1, \"slug\": \"$2\"}"
}

scope_ingress() {
  local scope_id="$1" service="$2" annotation="${3-}"
  jq -n --arg scope_id "$scope_id" --argjson service "$service" --arg annotation "$annotation" '{kind: "List", items: [{
    metadata: {name: "k-8-s-scope-\($scope_id)-internet-facing", labels: {scope_id: $scope_id},
      annotations: (if $annotation == "" then {} else {"alb.ingress.kubernetes.io/actions.bg-deployment": $annotation} end)},
    spec: {rules: [{host: "scope.example.com", http: {paths: [{path: "/", pathType: "Prefix", backend: {service: $service}}]}}]}
  }]}' > "$TEST_TMP/scope-$scope_id.json"
  mock_on kubectl "get ingress -n $NS -l scope_id=$scope_id -o json" --stdout-file "$TEST_TMP/scope-$scope_id.json"
}

no_scope_ingress() {
  mock_on kubectl "get ingress -n $NS -l scope_id=$1 -o json" --stdout '{"kind": "List", "items": []}'
}

orders_scope() {
  scope 2209183344 orders
  scope_ingress 2209183344 '{"name": "d-2209183344-301928811", "port": {"number": 8080}}'
}

disputes_scope() {
  scope 1804970690 disputes
  scope_ingress 1804970690 '{"name": "bg-deployment", "port": {"name": "use-annotation"}}' "$DISPUTES_ACTION"
}

live_ingress() {
  local filter="${1:-.}" index
  index=$(find "$TEST_TMP" -maxdepth 1 -name 'live-*.json' | wc -l | tr -d ' ')
  jq "$filter" "$ALB_FIXTURES/ingress.json" > "$TEST_TMP/live-$index.json"
  mock_on kubectl "get ingress $INGRESS *" --stdout-file "$TEST_TMP/live-$index.json"
}

no_live_ingress() {
  mock_on kubectl "get ingress $INGRESS *" --stdout ''
  mock_on kubectl "get ingress -n $NS -l service_id=$SERVICE_ID -o json" --stdout '{"kind": "List", "items": []}'
}

services_alive() {
  local name
  for name in "$@"; do
    mock_on kubectl "get service $name -n $NS -o json" --stdout "$(jq -nc --arg name "$name" '{kind: "Service", metadata: {name: $name}, spec: {ports: [{name: "http", port: 8080}]}}')"
  done
}

service_missing() {
  mock_on kubectl "get service $1 -n $NS -o json" --rc 1 --stderr "Error from server (NotFound): services \"$1\" not found"
}

replace_ok() {
  mock_on kubectl 'replace --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS replaced"
}

snapshot_saved() {
  mock_on kubectl "get configmap $SNAPSHOT -n $NS -o json" --rc 1 --stderr "Error from server (NotFound): configmaps \"$SNAPSHOT\" not found"
  mock_on kubectl 'create -f *' --stdout "configmap/$SNAPSHOT created"
}

service_rules() {
  mock_on np "service read --id $SERVICE_ID --format json" --stdout "$(jq -c .service <<<"$CONTEXT")"
}

patch_ok() {
  mock_on np "service read --id $SERVICE_ID --format json" --stdout "$(jq -c .service <<<"$CONTEXT")"
  mock_on np "service patch --id $SERVICE_ID *" --stdout "{\"id\": \"$SERVICE_ID\"}"
}

expected_ingress() {
  jq -S --arg rv "${2-48211934}" "{apiVersion, kind, metadata: {name: .metadata.name, namespace: .metadata.namespace, labels: .metadata.labels, annotations: .metadata.annotations}, spec}
    | .metadata.annotations[\"alb.ingress.kubernetes.io/target-group-attributes\"] = \"load_balancing.algorithm.type=least_outstanding_requests\"
    | if \$rv == \"\" then . else .metadata.resourceVersion = \$rv end | ${1:-.}" "$ALB_FIXTURES/ingress.json"
}

patched_body() {
  sed -n '/^np service patch /,$p' "$CALLS_FILE" | sed '1s/^np service patch --id [^ ]* --body //' | jq -c .
}

ONLY_ORDERS_AND_DISPUTES='.spec.rules[0].http.paths |= map(select(.path == "/orders" or .path == "/disputes"))'
WITHOUT_DISPUTES_ACTION='del(.metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"])'
DISPUTES_404="$WITHOUT_DISPUTES_ACTION | .spec.rules[0].http.paths[1].backend.service.name = \"response-404\""
ONLY_ROOT_404="$WITHOUT_DISPUTES_ACTION | .spec.rules[0].http.paths = [{path: \"/\", pathType: \"Prefix\", backend: {service: {name: \"response-404\", port: {name: \"use-annotation\"}}}}]"
LIST_CALL="np link list --nrn organization=1:account=2 --show-descendants --service-id $SERVICE_ID --limit 200 --offset 0 --format json"
LIVE_CALL="kubectl get ingress $INGRESS -n $NS -o json --ignore-not-found"
LEASE_CALL="kubectl get lease exposer-$SERVICE_ID -n $NS -o json"
LABEL_CALL="kubectl get ingress -n $NS -l service_id=$SERVICE_ID -o json"
ORDERS_CALLS="np scope read --id 2209183344 --format json
kubectl get ingress -n $NS -l scope_id=2209183344 -o json
kubectl get service d-2209183344-301928811 -n $NS -o json"
DISPUTES_CALLS="np scope read --id 1804970690 --format json
kubectl get ingress -n $NS -l scope_id=1804970690 -o json
kubectl get service d-1804970690-217383430 -n $NS -o json
kubectl get service d-1804970690-217383999 -n $NS -o json"
ORDERS_OUTPUT="Link orders: scope orders (2209183344), paths [\"/orders\"]
✓ $INGRESS /orders → d-2209183344-301928811:8080
1 service reference(s) are valid"
DISPUTES_OUTPUT="Link disputes: scope disputes (1804970690), paths [\"/disputes\"]
✓ $INGRESS /disputes → d-1804970690-217383430:8080
✓ $INGRESS /disputes → d-1804970690-217383999:8080
2 service reference(s) are valid"

@test "healthy links rebuild an equivalent ingress, then the rules and the snapshot are updated" {
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes active 1804970690 /disputes)"
  orders_scope
  disputes_scope
  services_alive d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999
  live_ingress "$ONLY_ORDERS_AND_DISPUTES"
  replace_ok
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "weights": [80, 20]}]'
  snapshot_saved
  patch_ok

  run_step "$LAST_SUCCESSFULLY_APPLIED" "$BUILD_CONTEXT" "$STEP" "$VERIFY" "$UPDATE_SERVICE"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
$DISPUTES_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes","/orders"] expected present)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /disputes: weights 20/80
  ✓ /orders: single target group
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully
Realigning the service rules with the published paths: [{"path":"/orders","scope":"orders"},{"path":"/disputes","scope":"disputes"}]
{"id": "$SERVICE_ID"}
configmap/$SNAPSHOT created
✓ Saved ingress [$INGRESS] as the last successfully applied snapshot $SNAPSHOT (token 3)
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
$ORDERS_CALLS
$DISPUTES_CALLS
$LEASE_CALL
kubectl replace --save-config -f $REBUILT_FILE
$LEASE_CALL
$LIVE_CALL
$(alb_calls)
$(alb_tags_call d00 d10 d11)
np service read --id $SERVICE_ID --format json
np service patch --id $SERVICE_ID --body $(jq --arg nrn "$NRN" '{attributes: .service.attributes, entity_nrn: $nrn}' <<<"$CONTEXT")
$LIVE_CALL
kubectl get configmap $SNAPSHOT -n $NS -o json
$LEASE_CALL
kubectl create -f $OUTPUT_DIR/$SNAPSHOT.json
EOF
  assert_same "rebuilt ingress" "$(expected_ingress "$ONLY_ORDERS_AND_DISPUTES")" "$(jq -S . "$REBUILT_FILE")"
}

@test "stale paths are verified absent once they leave the ALB" {
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes active 1804970690 /disputes)"
  orders_scope
  disputes_scope
  services_alive d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999
  live_ingress
  live_ingress "$ONLY_ORDERS_AND_DISPUTES"
  replace_ok
  mock_on kubectl 'get events *' --stdout '{"items": []}'
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "weights": [80, 20]}, {"path": "/payments", "weights": [1]}]'
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "weights": [80, 20]}]'

  run_step "$VERIFY" "$BUILD_CONTEXT" "$STEP"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
$DISPUTES_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes","/orders"] expected present, removed paths ["/payments","/pending"] expected absent)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /disputes: weights 20/80
  ✓ /orders: single target group
  ✗ /payments: still present in ALB
  ✓ /pending: removed from ALB
⚠ The ALB does not reflect the expected rules yet
ALB validation incomplete, checking Kubernetes events...
Waiting for ALB reconciliation... (0s/120s)
Checking domain: $DOMAIN
  ✓ /disputes: weights 20/80
  ✓ /orders: single target group
  ✓ /payments: removed from ALB
  ✓ /pending: removed from ALB
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
$ORDERS_CALLS
$DISPUTES_CALLS
$LEASE_CALL
kubectl replace --save-config -f $REBUILT_FILE
$LEASE_CALL
$LIVE_CALL
$(alb_calls)
$(alb_tags_call d20)
$(alb_tags_call d00 d10 d11)
kubectl get events -n $NS --field-selector involvedObject.name=$INGRESS,involvedObject.kind=Ingress -o json
sleep 10
$(alb_calls | tail -n +2)
$(alb_tags_call d00 d10 d11)
EOF
}

@test "a link to a deleted version gets 404 and is reported while the other link keeps working" {
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes active 1804970690 /disputes)"
  orders_scope
  disputes_scope
  services_alive d-2209183344-301928811 d-1804970690-217383430
  service_missing d-1804970690-217383999
  live_ingress "$ONLY_ORDERS_AND_DISPUTES"
  live_ingress "$ONLY_ORDERS_AND_DISPUTES | $DISPUTES_404"
  replace_ok
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "fixed": "404"}]'

  run_step "$VERIFY" "$BUILD_CONTEXT" "$STEP"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
Link disputes: scope disputes (1804970690), paths ["/disputes"]
✓ $INGRESS /disputes → d-1804970690-217383430:8080
✗ $INGRESS /disputes → d-1804970690-217383999:8080: service does not exist in namespace $NS
1 invalid service reference(s) of 2
⚠ Link disputes references services that do not exist or do not expose the port; its paths ["/disputes"] return 404
ingress.networking.k8s.io/$INGRESS replaced
Links to review:
  - disputes: invalid service references, paths ["/disputes"] return 404
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes","/orders"] expected present)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /disputes: fixed response 404
  ✓ /orders: single target group
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully
NEXT
EOF
  assert_same "rebuilt ingress" "$(expected_ingress "$ONLY_ORDERS_AND_DISPUTES | $DISPUTES_404")" "$(jq -S . "$REBUILT_FILE")"
}

@test "a link in updating is kept and reported, and a scope without ingress gets 404" {
  links_page 0 "$(link orders updating 2209183344 /orders /orders-v2)" "$(link pending active 3141592653 /pending)"
  orders_scope
  scope 3141592653 pending
  no_scope_ingress 3141592653
  services_alive d-2209183344-301928811
  live_ingress
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
⚠ Link orders is updating; its paths are kept
Rebuilding ingress [$INGRESS] from the template and the links
Link orders: scope orders (2209183344), paths ["/orders","/orders-v2"]
✓ $INGRESS /orders → d-2209183344-301928811:8080
✓ $INGRESS /orders-v2 → d-2209183344-301928811:8080
2 service reference(s) are valid
There is no ingress for scope 3141592653. Publishing its paths with response-404
Link pending: scope pending (3141592653), paths ["/pending"]
0 service reference(s) are valid
ingress.networking.k8s.io/$INGRESS replaced
Links to review:
  - orders: status updating, paths ["/orders","/orders-v2"] kept
NEXT
EOF
  assert_same "rebuilt ingress" "$(expected_ingress '
    del(.metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"])
    | .spec.rules[0].http.paths |= [.[0], (.[0] | .path = "/orders-v2"), .[3]]')" "$(jq -S . "$REBUILT_FILE")"
}

@test "a scope with an additional port publishes the backend of its main ingress" {
  links_page 0 "$(link orders active 2209183344 /orders)"
  scope 2209183344 orders
  jq -n '{kind: "List", items: [
    {metadata: {name: "k-8-s-orders-2209183344-http-9090-internet-facing", labels: {scope_id: "2209183344"}, annotations: {}},
      spec: {rules: [{http: {paths: [{path: "/", pathType: "Prefix", backend: {service: {name: "d-2209183344-301928811-http-9090", port: {number: 9090}}}}]}}]}},
    {metadata: {name: "k-8-s-orders-2209183344-internet-facing", labels: {scope_id: "2209183344"}, annotations: {}},
      spec: {rules: [{http: {paths: [{path: "/", pathType: "Prefix", backend: {service: {name: "d-2209183344-301928811", port: {number: 8080}}}}]}}]}}
  ]}' > "$TEST_TMP/scope-2209183344.json"
  mock_on kubectl "get ingress -n $NS -l scope_id=2209183344 -o json" --stdout-file "$TEST_TMP/scope-2209183344.json"
  services_alive d-2209183344-301928811
  live_ingress
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
NEXT
EOF
  assert_same "rebuilt ingress" "$(expected_ingress "$WITHOUT_DISPUTES_ACTION | .spec.rules[0].http.paths |= map(select(.path == \"/orders\"))")" "$(jq -S . "$REBUILT_FILE")"
}

@test "an exposer without links publishes / with response-404" {
  links_page 0
  live_ingress
  live_ingress "$ONLY_ROOT_404"
  replace_ok
  https_rules "$DOMAIN" '[{"path": "/", "fixed": "404"}]'
  snapshot_saved
  patch_ok

  run_step "$LAST_SUCCESSFULLY_APPLIED" "$BUILD_CONTEXT" "$STEP" "$VERIFY" "$UPDATE_SERVICE"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
ingress.networking.k8s.io/$INGRESS replaced
Waiting for ingress [$INGRESS] reconciliation (paths ["/"] expected present, removed paths ["/disputes","/orders","/payments","/pending"] expected absent)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /: fixed response 404
  ✓ /disputes: removed from ALB
  ✓ /orders: removed from ALB
  ✓ /payments: removed from ALB
  ✓ /pending: removed from ALB
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully
Realigning the service rules with the published paths: []
{"id": "$SERVICE_ID"}
configmap/$SNAPSHOT created
✓ Saved ingress [$INGRESS] as the last successfully applied snapshot $SNAPSHOT (token 3)
NEXT
EOF
  assert_same "rebuilt ingress" "$(expected_ingress "$ONLY_ROOT_404")" "$(jq -S . "$REBUILT_FILE")"
  assert_same "patched rules" "[]" "$(patched_body | jq -c .attributes.rules)"
}

@test "stale service rules are realigned with the links" {
  export ALB_RECONCILIATION_ENABLED=false
  context '[{"path": "/orders", "scope": "old-orders"}, {"path": "/gone", "scope": "gone"}]'
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes active 1804970690 /disputes)"
  orders_scope
  disputes_scope
  services_alive d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999
  live_ingress
  live_ingress "$ONLY_ORDERS_AND_DISPUTES"
  replace_ok
  patch_ok

  run_step "$LAST_SUCCESSFULLY_APPLIED" "$BUILD_CONTEXT" "$STEP" "$VERIFY" "$UPDATE_SERVICE"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
$DISPUTES_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes","/orders"] expected present, removed paths ["/payments","/pending"] expected absent)...
⚠ Skipping verification: ALB_RECONCILIATION_ENABLED is not true, so nothing is verified for paths ["/disputes","/orders"]. The controller aggregates its reconciliation event instead of emitting a new one, so only the ALB can confirm a rule update.
Realigning the service rules with the published paths: [{"path":"/orders","scope":"orders"},{"path":"/disputes","scope":"disputes"}]
{"id": "$SERVICE_ID"}
⚠ Skipping the last successfully applied snapshot: ALB_RECONCILIATION_ENABLED is not true, so the ingress was not verified in the ALB
NEXT
EOF
  assert_same "patched attributes" \
    "{\"attributes\":{\"domain\":\"$DOMAIN\",\"visibility\":\"internet-facing\",\"rules\":[{\"path\":\"/orders\",\"scope\":\"orders\"},{\"path\":\"/disputes\",\"scope\":\"disputes\"}]},\"entity_nrn\":\"$NRN\"}" \
    "$(patched_body)"
}

@test "paths declared by two links fail without applying" {
  links_page 0 "$(link orders active 2209183344 /orders /shared)" "$(link disputes updating 1804970690 /disputes /shared /orders)" "$(link old deleted 1937410075 /disputes)"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
⚠ Link disputes is updating; its paths are kept
Skipping link old: it is deleted
Error: these paths are declared by more than one link; delete or update one of them. The ingress was not changed.
  /orders: orders, disputes
  /shared: orders, disputes
EOF
  assert_calls "$LIST_CALL"
}

@test "deleting, deleted, cancelled, archiving and archived links are skipped" {
  links_page 0 "$(link a deleting 1 /a)" "$(link orders active 2209183344 /orders)" "$(link b deleted 2 /b)" "$(link c cancelled 3 /c)" "$(link d archiving 4 /orders)" "$(link e archived 5 /e)"
  orders_scope
  services_alive d-2209183344-301928811
  live_ingress
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Skipping link a: it is deleting
Skipping link b: it is deleted
Skipping link c: it is cancelled
Skipping link d: it is archiving
Skipping link e: it is archived
Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
$ORDERS_CALLS
$LEASE_CALL
kubectl replace --save-config -f $REBUILT_FILE
$LEASE_CALL
EOF
}

@test "links are read from every page, including a last page of exactly the limit" {
  local first=() second=() skipped="" i
  for i in $(seq 1 199); do
    first+=("$(link "c$i" cancelled 1 "/c$i")")
    second+=("$(link "d$i" deleted 2 "/d$i")")
  done
  links_page 0 "${first[@]}" "$(link orders active 2209183344 /orders)"
  links_page 200 "$(link disputes active 1804970690 /disputes)" "${second[@]}"
  links_page 400
  orders_scope
  disputes_scope
  services_alive d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999
  live_ingress
  replace_ok
  for i in $(seq 1 199); do skipped+="Skipping link c$i: it is cancelled"$'\n'; done
  for i in $(seq 1 199); do skipped+="Skipping link d$i: it is deleted"$'\n'; done

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
${skipped}Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
$DISPUTES_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
np link list --nrn organization=1:account=2 --show-descendants --service-id $SERVICE_ID --limit 200 --offset 200 --format json
np link list --nrn organization=1:account=2 --show-descendants --service-id $SERVICE_ID --limit 200 --offset 400 --format json
$LIVE_CALL
$ORDERS_CALLS
$DISPUTES_CALLS
$LEASE_CALL
kubectl replace --save-config -f $REBUILT_FILE
$LEASE_CALL
EOF
}

@test "a failed verification leaves the snapshot and the service attributes untouched" {
  export MAX_WAIT_SECONDS=10
  links_page 0 "$(link orders active 2209183344 /orders)"
  orders_scope
  services_alive d-2209183344-301928811
  live_ingress
  live_ingress ".spec.rules[0].http.paths |= [.[0]]"
  replace_ok
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [50, 50]}]'
  mock_on kubectl 'get events *' --stdout '{"items": []}'

  run_step "$LAST_SUCCESSFULLY_APPLIED" "$BUILD_CONTEXT" "$STEP" "$VERIFY" "$UPDATE_SERVICE"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
Waiting for ingress [$INGRESS] reconciliation (paths ["/orders"] expected present, removed paths ["/disputes","/payments","/pending"] expected absent)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✗ /orders: expected 1 target group, found 2
    - /orders, /orders/*: won by 443:1 (this ingress)
  ✓ /disputes: removed from ALB
  ✓ /payments: removed from ALB
  ✓ /pending: removed from ALB
⚠ The ALB does not reflect the expected rules yet
ALB validation incomplete, checking Kubernetes events...
Waiting for ALB reconciliation... (0s/10s)
✗ Timeout waiting for ingress reconciliation after 10 seconds

Diagnostic information:
1. Check ALB Ingress Controller logs:
   kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller

2. Check ingress status:
   kubectl describe ingress $INGRESS -n $NS

3. Recent events:
   none
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
$ORDERS_CALLS
$LEASE_CALL
kubectl replace --save-config -f $REBUILT_FILE
$LEASE_CALL
$LIVE_CALL
$(alb_calls)
$(alb_tags_call d00 d01)
kubectl get events -n $NS --field-selector involvedObject.name=$INGRESS,involvedObject.kind=Ingress -o json
sleep 10
kubectl get events -n $NS --field-selector involvedObject.name=$INGRESS,involvedObject.kind=Ingress -o json
EOF
}

@test "an error reading a scope ingress fails without applying" {
  links_page 0 "$(link orders active 2209183344 /orders)"
  scope 2209183344 orders
  mock_on kubectl "get ingress -n $NS -l scope_id=2209183344 -o json" --rc 1 --stderr 'Error from server (Forbidden): ingresses.networking.k8s.io is forbidden'
  live_ingress

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
Error from server (Forbidden): ingresses.networking.k8s.io is forbidden
Error: could not read the ingresses of scope 2209183344
The ingress was not changed; retry once the cause above is fixed.
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
np scope read --id 2209183344 --format json
kubectl get ingress -n $NS -l scope_id=2209183344 -o json
EOF
}

@test "an unparseable scope ingress list fails without applying instead of publishing 404" {
  links_page 0 "$(link orders active 2209183344 /orders)"
  scope 2209183344 orders
  mock_on kubectl "get ingress -n $NS -l scope_id=2209183344 -o json" --stdout 'not json'
  live_ingress

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
Error: invalid ingress list for scope 2209183344
The ingress was not changed; retry once the cause above is fixed.
EOF
}

@test "a link list error fails without reading the ingress" {
  mock_on np 'link list *' --rc 1 --stdout '{"error": "request failed with status 500: internal error"}'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Error: could not list the links of service $SERVICE_ID: {"error": "request failed with status 500: internal error"}
The ingress was not changed; retry once the cause above is fixed.
EOF
  assert_calls "$LIST_CALL"
}

@test "nothing of a stale live ingress survives: paths, annotations, hosts, labels and tls come from the template and the links" {
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes active 1804970690 /disputes)"
  orders_scope
  disputes_scope
  services_alive d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999
  live_ingress '
    .metadata.labels.team = "legacy"
    | .metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1937410075"] = "{\"type\":\"forward\",\"forwardConfig\":{\"targetGroups\":[{\"serviceName\":\"d-1937410075-219004417\",\"servicePort\":8080,\"weight\":100}]}}"
    | .metadata.annotations["alb.ingress.kubernetes.io/certificate-arn"] = "arn:aws:acm:us-east-1:111122223333:certificate/stale"
    | .spec.rules[0].http.paths += [{path: "/legacy", pathType: "Prefix", backend: {service: {name: "bg-deployment-1937410075", port: {name: "use-annotation"}}}}]
    | .spec.rules += [{host: "old.example.com", http: {paths: [{path: "/", pathType: "Prefix", backend: {service: {name: "d-1937410075-219004417", port: {number: 8080}}}}]}}]
    | .spec.tls = [{hosts: ["old.example.com"]}]'
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
$DISPUTES_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
$ORDERS_CALLS
$DISPUTES_CALLS
$LEASE_CALL
kubectl replace --save-config -f $REBUILT_FILE
$LEASE_CALL
EOF
  assert_same "rebuilt ingress" "$(expected_ingress "$ONLY_ORDERS_AND_DISPUTES")" "$(jq -S . "$REBUILT_FILE")"
}

@test "a failed link is kept only if its paths are in the service rules" {
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes failed 1804970690 /disputes)" "$(link rejected failed 3000000001 /orders)"
  orders_scope
  disputes_scope
  scope 3000000001 rejected
  services_alive d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999
  live_ingress "$ONLY_ORDERS_AND_DISPUTES"
  service_rules
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
⚠ Link disputes is failed; its paths are in the service rules and are kept
⚠ Link rejected is failed and none of its paths ["/orders"] is in the service rules; it is not published
Rebuilding ingress [$INGRESS] from the template and the links
$ORDERS_OUTPUT
$DISPUTES_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
Links to review:
  - disputes: status failed, paths ["/disputes"] kept
  - rejected: status failed, paths ["/orders"] not published
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
np service read --id $SERVICE_ID --format json
np scope read --id 1804970690 --format json
np scope read --id 3000000001 --format json
$LIVE_CALL
$ORDERS_CALLS
$DISPUTES_CALLS
$LEASE_CALL
kubectl replace --save-config -f $REBUILT_FILE
$LEASE_CALL
EOF
  assert_same "rebuilt ingress" "$(expected_ingress "$ONLY_ORDERS_AND_DISPUTES")" "$(jq -S . "$REBUILT_FILE")"
}

@test "a failed link keeps only its paths that are in the service rules" {
  links_page 0 "$(link disputes failed 1804970690 /disputes /disputes-v2)"
  disputes_scope
  services_alive d-1804970690-217383430 d-1804970690-217383999
  live_ingress
  service_rules
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
⚠ Link disputes is failed; only its paths in the service rules are kept: ["/disputes"] of ["/disputes","/disputes-v2"]
Rebuilding ingress [$INGRESS] from the template and the links
$DISPUTES_OUTPUT
ingress.networking.k8s.io/$INGRESS replaced
Links to review:
  - disputes: status failed, paths ["/disputes"] kept of ["/disputes","/disputes-v2"]
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
np service read --id $SERVICE_ID --format json
np scope read --id 1804970690 --format json
$LIVE_CALL
$DISPUTES_CALLS
$LEASE_CALL
kubectl replace --save-config -f $REBUILT_FILE
$LEASE_CALL
EOF
  run jq -c '[.spec.rules[0].http.paths[].path]' "$REBUILT_FILE"
  assert_output '["/disputes"]'
}

@test "a failed link whose registered paths no link declares fails without applying" {
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes failed 1804970690 /disputes-v2)"
  scope 1804970690 disputes
  service_rules

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Error: link disputes is failed and declares ["/disputes-v2"], but the service rules register ["/disputes"] for its scope disputes and no other link declares them. Refresh or update the link, then run rebuild-ingress again. The ingress was not changed.
EOF
  assert_calls <<EOF
$LIST_CALL
np service read --id $SERVICE_ID --format json
np scope read --id 1804970690 --format json
EOF
}

@test "a failed link that keeps its path but leaves another registered path of its scope fails without applying" {
  context '[{"path": "/orders", "scope": "orders"}, {"path": "/disputes", "scope": "disputes"}, {"path": "/disputes-old", "scope": "disputes"}]'
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes failed 1804970690 /disputes)"
  scope 1804970690 disputes
  service_rules

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Error: link disputes is failed and declares ["/disputes"], but the service rules register ["/disputes-old"] for its scope disputes and no other link declares them. Refresh or update the link, then run rebuild-ingress again. The ingress was not changed.
EOF
  assert_calls <<EOF
$LIST_CALL
np service read --id $SERVICE_ID --format json
np scope read --id 1804970690 --format json
EOF
}

@test "a rejected link of another scope does not hide a registered path that no other link of the scope declares" {
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes failed 1804970690 /disputes-v2)" "$(link rejected failed 3000000001 /disputes)"
  scope 1804970690 disputes
  service_rules

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Error: link disputes is failed and declares ["/disputes-v2"], but the service rules register ["/disputes"] for its scope disputes and no other link declares them. Refresh or update the link, then run rebuild-ingress again. The ingress was not changed.
EOF
  assert_calls <<EOF
$LIST_CALL
np service read --id $SERVICE_ID --format json
np scope read --id 1804970690 --format json
EOF
}

@test "two failed links of one scope do not count each other's registered paths as orphans" {
  context '[{"path": "/orders", "scope": "orders"}, {"path": "/disputes", "scope": "disputes"}, {"path": "/disputes-v2", "scope": "disputes"}]'
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes failed 1804970690 /disputes)" "$(link disputes-v2 failed 1804970690 /disputes-v2)"
  orders_scope
  disputes_scope
  services_alive d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999
  live_ingress
  service_rules
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  run jq -c '[.spec.rules[0].http.paths[].path]' "$REBUILT_FILE"
  assert_output '["/orders","/disputes","/disputes-v2"]'
}

@test "a registered path of a skipped link of the same scope is not an orphan of its failed link" {
  context '[{"path": "/orders", "scope": "orders"}, {"path": "/disputes", "scope": "disputes"}, {"path": "/disputes-old", "scope": "disputes"}]'
  links_page 0 "$(link orders active 2209183344 /orders)" "$(link disputes failed 1804970690 /disputes)" "$(link old archived 1804970690 /disputes-old)"
  orders_scope
  disputes_scope
  services_alive d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999
  live_ingress
  service_rules
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  run jq -c '[.spec.rules[0].http.paths[].path]' "$REBUILT_FILE"
  assert_output '["/orders","/disputes"]'
}

@test "paths with quotes and backslashes survive the link records" {
  links_page 0 "$(link orders active 2209183344 '/say"hi\there')"
  orders_scope
  services_alive d-2209183344-301928811
  live_ingress
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  run jq -r '.spec.rules[0].http.paths[].path' "$REBUILT_FILE"
  assert_output '/say"hi\there'
}

@test "a link page that cannot be read fails without applying, even after valid records" {
  jq -n --arg nrn "$NRN:scope=2209183344" '{results: [
    {id: "link-orders", slug: "orders", status: "active", entity_nrn: $nrn, attributes: {path: "/orders"}},
    {id: "link-bad", slug: "bad", status: "active", entity_nrn: $nrn, attributes: {path: "/bad", additional_paths: "broken"}}
  ]}' > "$TEST_TMP/links-bad.json"
  mock_on np "link list --nrn organization=1:account=2 --show-descendants --service-id $SERVICE_ID --limit 200 --offset 0 --format json" --stdout-file "$TEST_TMP/links-bad.json"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Error: invalid link list response for service $SERVICE_ID: $(cat "$TEST_TMP/links-bad.json")
The ingress was not changed; retry once the cause above is fixed.
EOF
  assert_calls "$LIST_CALL"
}

@test "invalid service rules fail without applying" {
  links_page 0 "$(link disputes failed 1804970690 /disputes)"
  mock_on np "service read --id $SERVICE_ID --format json" --stdout '{"attributes": {"rules": "broken"}}'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Error: could not read the rules of service $SERVICE_ID: {"attributes": {"rules": "broken"}}
The ingress was not changed; retry once the cause above is fixed.
EOF
}

@test "a live ingress on another ALB fails without applying" {
  links_page 0 "$(link orders active 2209183344 /orders)"
  live_ingress '.metadata.annotations["alb.ingress.kubernetes.io/scheme"] = "internal" | .metadata.annotations["alb.ingress.kubernetes.io/group.name"] = "k8s-nullplatform-internal"'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Error: ingress [$INGRESS] uses another ALB than the one resolved now; rebuilding it would move the exposer to that ALB. The ingress was not changed.
  alb.ingress.kubernetes.io/group.name: live k8s-nullplatform-internal, resolved now k8s-nullplatform-internet-facing
  alb.ingress.kubernetes.io/scheme: live internal, resolved now internet-facing
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
EOF
}

@test "an ingress found by its service_id label under another name is rebuilt with that name" {
  links_page 0 "$(link orders active 2209183344 /orders)"
  orders_scope
  services_alive d-2209183344-301928811
  mock_on kubectl "get ingress $INGRESS *" --stdout ''
  jq -c '{kind: "List", items: [.metadata.name = "legacy-exposer"]}' "$ALB_FIXTURES/ingress.json" > "$TEST_TMP/labeled.json"
  mock_on kubectl "get ingress -n $NS -l service_id=$SERVICE_ID -o json" --stdout-file "$TEST_TMP/labeled.json"
  replace_ok

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Rebuilding ingress [legacy-exposer] from the template and the links
${ORDERS_OUTPUT//$INGRESS/legacy-exposer}
ingress.networking.k8s.io/$INGRESS replaced
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
$LABEL_CALL
$ORDERS_CALLS
$LEASE_CALL
kubectl replace --save-config -f $REBUILT_FILE
$LEASE_CALL
EOF
  run jq -r '[.metadata.name, .metadata.resourceVersion] | join(" ")' "$REBUILT_FILE"
  assert_output "legacy-exposer 48211934"
}

@test "a missing ingress is created from the template and the links" {
  links_page 0 "$(link orders active 2209183344 /orders)"
  orders_scope
  services_alive d-2209183344-301928811
  no_live_ingress
  mock_on kubectl 'create --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS created"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Ingress [$INGRESS] does not exist; creating it from the template and the links
$ORDERS_OUTPUT
ingress.networking.k8s.io/$INGRESS created
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
$LABEL_CALL
$ORDERS_CALLS
$LEASE_CALL
kubectl create --save-config -f $REBUILT_FILE
$LEASE_CALL
EOF
  assert_same "rebuilt ingress" "$(expected_ingress '
    del(.metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"])
    | .spec.rules[0].http.paths |= [.[0]]' '')" "$(jq -S . "$REBUILT_FILE")"
}

@test "a missing ingress without links is created with / → response-404" {
  links_page 0
  no_live_ingress
  mock_on kubectl 'create --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS created"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Listing the links of service $SERVICE_ID
Ingress [$INGRESS] does not exist; creating it from the template and the links
ingress.networking.k8s.io/$INGRESS created
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$LIVE_CALL
$LABEL_CALL
$LEASE_CALL
kubectl create --save-config -f $REBUILT_FILE
$LEASE_CALL
EOF
  assert_same "rebuilt ingress" "$(expected_ingress "$ONLY_ROOT_404" '')" "$(jq -S . "$REBUILT_FILE")"
}

@test "the workflow is named after the action slug and realigns the rules and saves the snapshot after verifying" {
  local workflow="$REPO_ROOT/workflows/rebuild-ingress.yaml"
  local spec="$REPO_ROOT/specs/service-actions/rebuild-ingress.json.tpl"

  run yq -r '[.steps[].file] | join(" ")' "$workflow"
  assert_output '$SERVICE_PATH/scripts/fetch_provider_data $SERVICE_PATH/scripts/build_service_context $SERVICE_PATH/scripts/lease $SERVICE_PATH/scripts/rebuild_ingress $SERVICE_PATH/scripts/update_service $SERVICE_PATH/scripts/last_successfully_applied'
  run yq -r '.steps[] | select(.name == "rebuild_ingress") | [.post.file, .post.configuration.VERIFY_SCOPE] | join(" ")' "$workflow"
  assert_output '$SERVICE_PATH/scripts/verify_ingress_reconciliation all'
  run yq -r '.steps[] | select(.name == "rebuild_ingress") | .output | map(.name) | join(" ")' "$workflow"
  assert_output 'REBUILT_RULES REMOVED_PATHS'
  run yq -r '[.steps[].configuration // {} | to_entries[] | "\(.key)=\(.value)"] | join(" ")' "$workflow"
  assert_output 'LEASE_ACTION=acquire TEMPLATE=$SERVICE_PATH/templates/empty.yaml.tpl ACTION=rebuild LAST_SUCCESSFULLY_APPLIED_ACTION=save'
  run yq -r '.steps[0].output | map(.name) | join(" ")' "$workflow"
  assert_output 'K8S_NAMESPACE ALB_NAME VISIBILITY'
  run bash -c "sed 's/{{ env.Getenv \"SERVICE_SPECIFICATION_ID\" }}/spec-1/' '$spec' | jq -r '[.slug, .type, .service_specification_id] | join(\" \")'"
  assert_output 'rebuild-ingress custom spec-1'
}
