#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'
load '../helpers/alb'
load '../helpers/lease'

DOMAIN="api.dev.spin.example.com"
SERVICE_ID="4f3fc1da-10bf-47e7-8dd8-b9febc3ddea1"
INGRESS="k-8-s-spin-public-$SERVICE_ID-public"
SNAPSHOT="exposer-$SERVICE_ID-last-successfully-applied"
LAST_APPLIED="kubectl.kubernetes.io/last-applied-configuration"

setup() {
  setup_common
  export SERVICE_PATH="$TEST_TMP/service"
  export K8S_NAMESPACE="nullplatform"
  export VISIBILITY="internet-facing"
  export ALB_RECONCILIATION_ENABLED="true"
  export LAST_SUCCESSFULLY_APPLIED_ACTION="save"
  export LEASE_TOKEN=5
  alb_setup
  lease_setup
  STEP="$REPO_ROOT/scripts/last_successfully_applied"
  VERIFY="$REPO_ROOT/scripts/verify_ingress_reconciliation"
  BUILD_CONTEXT="$REPO_ROOT/scripts/build_context"
}

link_context() {
  local path="$1"
  export CONTEXT
  CONTEXT=$(jq -n --arg path "$path" --arg domain "$DOMAIN" --arg service_id "$SERVICE_ID" '{
    id: "action-1", slug: "refresh", type: "custom",
    entity_nrn: "organization=1:account=2:namespace=3:application=4:scope=1804970690",
    service: {id: $service_id, slug: "spin-public", attributes: {domain: $domain, rules: []}},
    link: {id: "link-1", slug: "disputes", attributes: {path: $path}},
    tags: {scope_id: "1804970690", scope: "disputes"},
    parameters: {}
  }')
  OUTPUT_DIR="$SERVICE_PATH/output/spin-public-$SERVICE_ID/refresh-action-1"
  lease_is action-1 "$LEASE_NOW" "$LEASE_TOKEN"
}

service_context() {
  local type="$1"
  export CONTEXT
  CONTEXT=$(jq -n --arg type "$type" --arg domain "$DOMAIN" --arg service_id "$SERVICE_ID" '{
    id: "action-2", slug: $type, type: $type,
    service: {id: $service_id, slug: "spin-public", attributes: {}},
    parameters: {domain: $domain}
  }')
  OUTPUT_DIR="$SERVICE_PATH/output/spin-public-$SERVICE_ID/$type-action-2"
  lease_is action-2 "$LEASE_NOW" "$LEASE_TOKEN"
}

live_ingress() {
  local filter="${1:-.}"
  jq --arg key "$LAST_APPLIED" "
    .metadata.annotations[\$key] = \"{\\\"kind\\\":\\\"Ingress\\\"}\"
    | .metadata.uid = \"0d7c\"
    | .metadata.creationTimestamp = \"2026-10-01T00:00:00Z\"
    | .metadata.managedFields = [{manager: \"kubectl-client-side-apply\", operation: \"Update\"}]
    | $filter" "$ALB_FIXTURES/ingress.json" > "$TEST_TMP/ingress.json"
  mock_on kubectl 'get ingress *' --stdout-file "$TEST_TMP/ingress.json"
}

no_snapshot() {
  mock_on kubectl "get configmap $SNAPSHOT -n nullplatform -o json" --rc 1 --stderr "Error from server (NotFound): configmaps \"$SNAPSHOT\" not found"
}

saved_snapshot() {
  local token="${1-}"
  mock_on kubectl "get configmap $SNAPSHOT -n nullplatform -o json" --stdout "$(jq -n --arg name "$SNAPSHOT" --arg token "$token" '{
    apiVersion: "v1", kind: "ConfigMap", metadata: {name: $name, resourceVersion: "777"},
    data: (if $token == "" then {} else {token: $token, ingress: "{}"} end)
  }')"
}

manifest() {
  jq -S '.data.date |= (if test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$") then "DATE" else . end) | .data.ingress |= "INGRESS"' "$OUTPUT_DIR/$SNAPSHOT.json"
}

expected_manifest() {
  local action="$1" action_id="$2" resource_version="${3:-}"
  jq -nS --arg name "$SNAPSHOT" --arg service_id "$SERVICE_ID" --arg action "$action" --arg action_id "$action_id" --arg rv "$resource_version" --arg token "$LEASE_TOKEN" '{
    apiVersion: "v1", kind: "ConfigMap",
    metadata: ({name: $name, namespace: "nullplatform", labels: {nullplatform: "true", service_id: $service_id}}
      + (if $rv == "" then {} else {resourceVersion: $rv} end)),
    data: {ingress: "INGRESS", action: $action, action_id: $action_id, token: $token, date: "DATE"}
  }'
}

saved_ingress() {
  jq -S '.data.ingress | fromjson' "$OUTPUT_DIR/$SNAPSHOT.json"
}

snapshot_of() {
  mock_on kubectl "get configmap $SNAPSHOT -n nullplatform -o json" --stdout "$(jq -n --arg name "$SNAPSHOT" --arg ingress "$(jq -c "$1" "$ALB_FIXTURES/ingress.json")" '{
    apiVersion: "v1", kind: "ConfigMap", metadata: {name: $name, resourceVersion: "777"},
    data: {ingress: $ingress, action: "link", action_id: "action-0", date: "2026-10-20T15:00:00Z"}
  }')"
}

SERVICES="d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999 d-1937410075-219004417"

services_alive() {
  local name
  for name in "$@"; do
    mock_on kubectl "get service $name -n nullplatform -o json" --stdout "$(jq -nc --arg name "$name" '{kind: "Service", metadata: {name: $name}, spec: {ports: [{name: "http", port: 8080}]}}')"
  done
}

all_paths_rules() {
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "weights": [80, 20]}, {"path": "/payments", "weights": [1]}, {"path": "/pending", "fixed": "404"}]'
}

VERIFIED_DISPUTES="Waiting for ingress [$INGRESS] reconciliation (paths [\"/disputes\"] expected present)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /disputes: weights 20/80
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully"
SAVED="✓ Saved ingress [$INGRESS] as the last successfully applied snapshot $SNAPSHOT (token 5)"
VERIFY_INGRESS_CALL="kubectl get ingress $INGRESS -n nullplatform -o json --ignore-not-found"
SAVE_READS="kubectl get ingress $INGRESS -n nullplatform -o json --ignore-not-found
kubectl get configmap $SNAPSHOT -n nullplatform -o json"
LEASE_CALL="kubectl get lease exposer-$SERVICE_ID -n nullplatform -o json"
SNAPSHOT_HINT="The snapshot was not saved, but the ingress and the service rules are already updated; run rebuild-ingress to save a new snapshot (restore-ingress would return to the previous one)."

@test "a refresh verified in the ALB saves the snapshot" {
  link_context /disputes
  live_ingress
  https_rules "$DOMAIN" '[{"path": "/disputes", "weights": [80, 20]}]'
  no_snapshot
  mock_on kubectl 'create -f *' --stdout "configmap/$SNAPSHOT created"

  run_step "$STEP" "$BUILD_CONTEXT" "$VERIFY"

  assert_next
  assert_output <<EOF
$VERIFIED_DISPUTES
configmap/$SNAPSHOT created
$SAVED
NEXT
EOF
  assert_calls <<EOF
$VERIFY_INGRESS_CALL
$(alb_calls)
$(alb_tags_call d00 d01)
$SAVE_READS
$LEASE_CALL
kubectl create -f $OUTPUT_DIR/$SNAPSHOT.json
EOF
  assert_same manifest "$(expected_manifest refresh action-1)" "$(manifest)"
}

@test "a link action keeps the snapshot when another path changed and the whole ingress is not reconciled in the ALB" {
  link_context /disputes
  export LAST_SUCCESSFULLY_APPLIED_SCOPE=link
  live_ingress
  snapshot_of '(.spec.rules[0].http.paths[] | select(.path == "/orders") | .backend.service.name) = "d-2209183344-100000000"'
  services_alive $SERVICES
  https_rules "$DOMAIN" '[{"path": "/disputes", "weights": [80, 20]}, {"path": "/payments", "weights": [1]}, {"path": "/pending", "fixed": "404"}]'
  mock_on kubectl 'get events *' --stdout '{"items": []}'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  [[ "${lines[0]}" == "Paths [\"/orders\"] of ingress [$INGRESS] changed since the snapshot saved by link at 2026-10-20T15:00:00Z and this action did not verify them; verifying the whole ingress before replacing it" ]] || false
  grep -qxF "  ✗ /orders: missing rule" <<<"$output" || false
  [[ "${lines[${#lines[@]}-2]}" == '⚠ The whole ingress could not be verified, so the snapshot is kept. Run rebuild-ingress, or the action again once the cause above is fixed, to save a new one.' ]] || false
  run grep -c '^kubectl replace\|^kubectl create' "$CALLS_FILE"
  assert_output 0
}

@test "a link action replaces the snapshot when another path changed and the whole ingress verifies" {
  link_context /disputes
  export LAST_SUCCESSFULLY_APPLIED_SCOPE=link
  live_ingress
  snapshot_of '(.spec.rules[0].http.paths[] | select(.path == "/orders") | .backend.service.name) = "d-2209183344-100000000"'
  services_alive $SERVICES
  all_paths_rules
  mock_on kubectl 'replace -f *' --stdout "configmap/$SNAPSHOT replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  [[ "${lines[0]}" == "Paths [\"/orders\"] of ingress [$INGRESS] changed since the snapshot saved by link at 2026-10-20T15:00:00Z and this action did not verify them; verifying the whole ingress before replacing it" ]] || false
  grep -qxF '✓ ALB configuration validated successfully' <<<"$output" || false
  grep -qxF "$SAVED" <<<"$output" || false
  run grep -c "^kubectl replace -f $OUTPUT_DIR/$SNAPSHOT.json" "$CALLS_FILE"
  assert_output 1
}

@test "the first link after create replaces the create snapshot once the whole ingress verifies" {
  link_context /disputes
  export LAST_SUCCESSFULLY_APPLIED_SCOPE=link
  live_ingress
  snapshot_of '.spec.rules[0].http.paths = [{path: "/", pathType: "Prefix", backend: {service: {name: "response-404", port: {name: "use-annotation"}}}}]'
  services_alive $SERVICES
  all_paths_rules
  mock_on kubectl 'replace -f *' --stdout "configmap/$SNAPSHOT replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  [[ "${lines[0]}" == "Paths [\"/\",\"/orders\",\"/payments\",\"/pending\"] of ingress [$INGRESS] changed since the snapshot saved by link at 2026-10-20T15:00:00Z and this action did not verify them; verifying the whole ingress before replacing it" ]] || false
  grep -qxF "$SAVED" <<<"$output" || false
}

@test "a pathType change on another path also needs the whole ingress verified" {
  link_context /disputes
  export LAST_SUCCESSFULLY_APPLIED_SCOPE=link
  live_ingress
  snapshot_of '(.spec.rules[0].http.paths[] | select(.path == "/orders") | .pathType) = "Exact"'
  services_alive $SERVICES
  all_paths_rules
  mock_on kubectl 'replace -f *' --stdout "configmap/$SNAPSHOT replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  [[ "${lines[0]}" == "Paths [\"/orders\"] of ingress [$INGRESS] changed since the snapshot saved by link at 2026-10-20T15:00:00Z and this action did not verify them; verifying the whole ingress before replacing it" ]] || false
}

@test "a link action replaces the snapshot when only its own paths changed" {
  link_context /disputes
  export LAST_SUCCESSFULLY_APPLIED_SCOPE=link
  live_ingress
  snapshot_of '.spec.rules[0].http.paths |= map(select(.path != "/disputes"))'
  mock_on kubectl 'replace -f *' --stdout "configmap/$SNAPSHOT replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
configmap/$SNAPSHOT replaced
$SAVED
NEXT
EOF
  assert_calls <<EOF
$SAVE_READS
$LEASE_CALL
kubectl replace -f $OUTPUT_DIR/$SNAPSHOT.json
EOF
}

@test "a rebuild replaces the snapshot even when other paths changed" {
  link_context /disputes
  live_ingress
  snapshot_of '(.spec.rules[0].http.paths[] | select(.path == "/orders") | .backend.service.name) = "d-2209183344-100000000"'
  mock_on kubectl 'replace -f *' --stdout "configmap/$SNAPSHOT replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
configmap/$SNAPSHOT replaced
$SAVED
NEXT
EOF
}

@test "a refresh whose snapshot cannot be saved warns and passes" {
  link_context /disputes
  export LAST_SUCCESSFULLY_APPLIED_REQUIRED=false
  live_ingress
  no_snapshot
  mock_on kubectl 'create -f *' --rc 1 --stderr "Error from server (Forbidden): configmaps is forbidden"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
Error from server (Forbidden): configmaps is forbidden
Error: could not save the last successfully applied snapshot $SNAPSHOT
⚠ The ingress was applied and verified, but the last successfully applied snapshot could not be saved; the previous one is kept
NEXT
EOF
}

@test "the snapshot keeps spec, labels and annotations without status, managedFields or last-applied-configuration" {
  link_context /disputes
  live_ingress
  no_snapshot
  mock_on kubectl 'create -f *' --stdout "configmap/$SNAPSHOT created"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
configmap/$SNAPSHOT created
$SAVED
NEXT
EOF
  run saved_ingress
  assert_output "$(jq -S '{
    apiVersion, kind,
    metadata: {name: .metadata.name, namespace: .metadata.namespace, labels: .metadata.labels, annotations: .metadata.annotations},
    spec
  }' "$ALB_FIXTURES/ingress.json")"
  run jq -r '.data.ingress | fromjson | [paths | map(tostring) | join(".")] | map(select(test("status|managedFields|resourceVersion|uid|creationTimestamp|generation|last-applied"))) | length' "$OUTPUT_DIR/$SNAPSHOT.json"
  assert_output 0
}

@test "a refresh that only changes weights replaces the older snapshot with its resourceVersion" {
  link_context /disputes
  live_ingress
  saved_snapshot 4
  mock_on kubectl 'replace -f *' --stdout "configmap/$SNAPSHOT replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
configmap/$SNAPSHOT replaced
$SAVED
NEXT
EOF
  assert_calls <<EOF
$SAVE_READS
$LEASE_CALL
kubectl replace -f $OUTPUT_DIR/$SNAPSHOT.json
EOF
  assert_same manifest "$(expected_manifest refresh action-1 777)" "$(manifest)"
  run jq -r '.data.ingress | fromjson | .metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"] | fromjson | [.forwardConfig.targetGroups[].weight] | join("/")' "$OUTPUT_DIR/$SNAPSHOT.json"
  assert_output '80/20'
}

@test "a snapshot without a token, saved before the Lease existed, is replaced" {
  link_context /disputes
  live_ingress
  saved_snapshot
  mock_on kubectl 'replace -f *' --stdout "configmap/$SNAPSHOT replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
configmap/$SNAPSHOT replaced
$SAVED
NEXT
EOF
  assert_same manifest "$(expected_manifest refresh action-1 777)" "$(manifest)"
}

@test "a snapshot with a greater or equal token is not overwritten" {
  local token
  for token in 7 5; do
    : > "$CALLS_FILE"
    rm -rf "$MOCK_DIR/kubectl"
    link_context /disputes
    live_ingress
    saved_snapshot "$token"

    run_step "$STEP" "$BUILD_CONTEXT"

    assert_next
    assert_output <<EOF
Kept the last successfully applied snapshot $SNAPSHOT: its token $token is not older than this action's token 5
NEXT
EOF
    assert_calls "$SAVE_READS"
  done
}

@test "a conflict saving the snapshot reads it again and compares the tokens" {
  link_context /disputes
  live_ingress
  saved_snapshot 3
  saved_snapshot 6
  mock_on kubectl 'replace -f *' --rc 1 --stderr "Error from server (Conflict): Operation cannot be fulfilled on configmaps \"$SNAPSHOT\": the object has been modified"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
The last successfully applied snapshot $SNAPSHOT changed meanwhile; reading it again
Kept the last successfully applied snapshot $SNAPSHOT: its token 6 is not older than this action's token 5
NEXT
EOF
  assert_calls <<EOF
$SAVE_READS
$LEASE_CALL
kubectl replace -f $OUTPUT_DIR/$SNAPSHOT.json
$SAVE_READS
EOF
}

@test "a Lease that expired before writing the snapshot fails without writing and suggests rebuild-ingress" {
  link_context /disputes
  rm -rf "$MOCK_DIR/kubectl"
  lease_is action-1 $((LEASE_NOW - 145)) 5
  live_ingress
  saved_snapshot 4

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output "Error: the Lease exposer-$SERVICE_ID has 5s left and this write needs 10s. $SNAPSHOT_HINT"
  assert_calls <<EOF
$SAVE_READS
$LEASE_CALL
EOF
}

@test "a Lease another action took fails without writing and suggests rebuild-ingress" {
  link_context /disputes
  rm -rf "$MOCK_DIR/kubectl"
  lease_is action-3 "$LEASE_NOW" 6
  live_ingress
  no_snapshot

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Error: the Lease exposer-$SERVICE_ID is held by action-3, not by this action
$SNAPSHOT_HINT
EOF
  assert_calls <<EOF
$SAVE_READS
$LEASE_CALL
EOF
}

@test "saving without a Lease token fails before reading anything" {
  link_context /disputes
  unset LEASE_TOKEN

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output "Error: LEASE_TOKEN is not set; take the Lease before saving the last successfully applied snapshot"
  assert_calls ''
}

@test "a snapshot created or changed meanwhile is read again and replaced with the current ingress" {
  link_context /disputes
  live_ingress
  jq '.spec.rules[0].http.paths += [{"path": "/added-meanwhile", "pathType": "Prefix", "backend": {"service": {"name": "d-1-2", "port": {"number": 80}}}}]' "$TEST_TMP/ingress.json" > "$TEST_TMP/ingress-newer.json"
  mock_on kubectl 'get ingress *' --stdout-file "$TEST_TMP/ingress-newer.json"
  no_snapshot
  saved_snapshot
  mock_on kubectl 'create -f *' --rc 1 --stderr "Error from server (AlreadyExists): configmaps \"$SNAPSHOT\" already exists"
  mock_on kubectl 'replace -f *' --rc 1 --stderr "Error from server (Conflict): Operation cannot be fulfilled on configmaps \"$SNAPSHOT\": the object has been modified"
  mock_on kubectl 'replace -f *' --stdout "configmap/$SNAPSHOT replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
The last successfully applied snapshot $SNAPSHOT changed meanwhile; reading it again
The last successfully applied snapshot $SNAPSHOT changed meanwhile; reading it again
configmap/$SNAPSHOT replaced
$SAVED
NEXT
EOF
  assert_calls <<EOF
$SAVE_READS
$LEASE_CALL
kubectl create -f $OUTPUT_DIR/$SNAPSHOT.json
$SAVE_READS
$LEASE_CALL
kubectl replace -f $OUTPUT_DIR/$SNAPSHOT.json
$SAVE_READS
$LEASE_CALL
kubectl replace -f $OUTPUT_DIR/$SNAPSHOT.json
EOF
  assert_same manifest "$(expected_manifest refresh action-1 777)" "$(manifest)"
  run jq -c '[.data.ingress | fromjson | .spec.rules[0].http.paths[].path | select(. == "/added-meanwhile")]' "$OUTPUT_DIR/$SNAPSHOT.json"
  assert_output '["/added-meanwhile"]'
}

@test "an ingress found by its service_id label under another name is saved" {
  link_context /disputes
  mock_on kubectl "get ingress $INGRESS *" --stdout ""
  jq -c '{items: [.metadata.name = "legacy-exposer"]}' "$ALB_FIXTURES/ingress.json" > "$TEST_TMP/labeled.json"
  mock_on kubectl "get ingress -n nullplatform -l service_id=$SERVICE_ID -o json" --stdout-file "$TEST_TMP/labeled.json"
  no_snapshot
  mock_on kubectl 'create -f *' --stdout "configmap/$SNAPSHOT created"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
configmap/$SNAPSHOT created
✓ Saved ingress [legacy-exposer] as the last successfully applied snapshot $SNAPSHOT (token 5)
NEXT
EOF
  assert_calls <<EOF
kubectl get ingress $INGRESS -n nullplatform -o json --ignore-not-found
kubectl get ingress -n nullplatform -l service_id=$SERVICE_ID -o json
kubectl get configmap $SNAPSHOT -n nullplatform -o json
$LEASE_CALL
kubectl create -f $OUTPUT_DIR/$SNAPSHOT.json
EOF
  run jq -r '.data.ingress | fromjson | .metadata.name' "$OUTPUT_DIR/$SNAPSHOT.json"
  assert_output legacy-exposer
}

@test "without an ingress by name or label the snapshot is not saved" {
  link_context /disputes
  mock_on kubectl "get ingress $INGRESS *" --stdout ""
  mock_on kubectl "get ingress -n nullplatform -l service_id=$SERVICE_ID -o json" --stdout '{"items": []}'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output "Error: no ingress named [$INGRESS] or labeled service_id=$SERVICE_ID to save the last successfully applied snapshot"
  assert_calls <<EOF
kubectl get ingress $INGRESS -n nullplatform -o json --ignore-not-found
kubectl get ingress -n nullplatform -l service_id=$SERVICE_ID -o json
EOF
}

@test "an API error reading the ingress fails without writing the snapshot" {
  link_context /disputes
  mock_on kubectl "get ingress $INGRESS *" --rc 1 --stderr "Error from server (Forbidden): ingresses is forbidden"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Error from server (Forbidden): ingresses is forbidden
Error: could not read ingress [$INGRESS] to save the last successfully applied snapshot
EOF
  assert_calls "kubectl get ingress $INGRESS -n nullplatform -o json --ignore-not-found"
}

@test "a failed verification does not save the snapshot" {
  link_context /missing
  live_ingress

  run_step "$STEP" "$BUILD_CONTEXT" "$VERIFY"

  assert_no_next
  assert_output <<EOF
Waiting for ingress [$INGRESS] reconciliation (paths ["/missing"] expected present)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
✗ Cannot verify the ALB for ingress [$INGRESS]:
  - /missing: path is not in the ingress
EOF
  assert_calls "$VERIFY_INGRESS_CALL"
}

@test "with ALB verification disabled the snapshot is not saved" {
  link_context /disputes
  export ALB_RECONCILIATION_ENABLED=false

  run_step "$STEP" "$BUILD_CONTEXT" "$VERIFY"

  assert_next
  assert_output <<EOF
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes"] expected present)...
⚠ Skipping verification: ALB_RECONCILIATION_ENABLED is not true, so nothing is verified for paths ["/disputes"]. The controller aggregates its reconciliation event instead of emitting a new one, so only the ALB can confirm a rule update.
⚠ Skipping the last successfully applied snapshot: ALB_RECONCILIATION_ENABLED is not true, so the ingress was not verified in the ALB
NEXT
EOF
  assert_calls ''
}

@test "service creation verified in the ALB saves the first snapshot" {
  service_context create
  live_ingress '.spec.rules[0].http.paths = [{"path": "/", "pathType": "Prefix", "backend": {"service": {"name": "response-404", "port": {"name": "use-annotation"}}}}]'
  https_rules "$DOMAIN" '[{"path": "/", "fixed": "404"}]'
  no_snapshot
  mock_on kubectl 'create -f *' --stdout "configmap/$SNAPSHOT created"

  IS_SERVICE_CREATION=true run_step "$STEP" "$BUILD_CONTEXT" "$VERIFY"

  assert_next
  assert_output <<EOF
Waiting for ingress [$INGRESS] reconciliation...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
✓ Domain rule is configured in ALB
✓ ALB configuration validated successfully
configmap/$SNAPSHOT created
$SAVED
NEXT
EOF
  assert_calls <<EOF
$VERIFY_INGRESS_CALL
$(alb_calls)
$SAVE_READS
$LEASE_CALL
kubectl create -f $OUTPUT_DIR/$SNAPSHOT.json
EOF
  assert_same manifest "$(expected_manifest create action-2)" "$(manifest)"
}

@test "service creation without ALB verification skips the first snapshot" {
  service_context create
  export ALB_RECONCILIATION_ENABLED=false

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
⚠ Skipping the last successfully applied snapshot: ALB_RECONCILIATION_ENABLED is not true, so the ingress was not verified in the ALB
NEXT
EOF
  assert_calls ''
}

@test "an API error reading the snapshot fails without writing it" {
  link_context /disputes
  live_ingress
  mock_on kubectl "get configmap $SNAPSHOT -n nullplatform -o json" --rc 1 --stderr "Error from server (Forbidden): configmaps \"$SNAPSHOT\" is forbidden"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output "Error: could not read the last successfully applied snapshot $SNAPSHOT in namespace nullplatform: Error from server (Forbidden): configmaps \"$SNAPSHOT\" is forbidden"
  assert_calls "$SAVE_READS"
}

@test "a failed write fails the step" {
  link_context /disputes
  live_ingress
  no_snapshot
  mock_on kubectl 'create -f *' --rc 1 --stderr "Error from server (Forbidden): configmaps is forbidden"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Error from server (Forbidden): configmaps is forbidden
Error: could not save the last successfully applied snapshot $SNAPSHOT
EOF
}

@test "exposer delete removes the snapshot" {
  service_context delete
  export LAST_SUCCESSFULLY_APPLIED_ACTION=delete
  mock_on kubectl "delete configmap $SNAPSHOT *" --stdout "configmap \"$SNAPSHOT\" deleted"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
configmap "$SNAPSHOT" deleted
NEXT
EOF
  assert_calls "kubectl delete configmap $SNAPSHOT -n nullplatform --ignore-not-found"
}

@test "a failed delete fails the step" {
  service_context delete
  export LAST_SUCCESSFULLY_APPLIED_ACTION=delete
  mock_on kubectl "delete configmap $SNAPSHOT *" --rc 1 --stderr "Error from server (Forbidden): configmaps is forbidden"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Error from server (Forbidden): configmaps is forbidden
Error: could not delete the last successfully applied snapshot $SNAPSHOT
EOF
}

@test "a forbidden delete without ALB verification warns and continues" {
  service_context delete
  export LAST_SUCCESSFULLY_APPLIED_ACTION=delete ALB_RECONCILIATION_ENABLED=false
  mock_on kubectl "delete configmap $SNAPSHOT *" --rc 1 --stderr "Error from server (Forbidden): configmaps is forbidden"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
⚠ Could not delete the last successfully applied snapshot $SNAPSHOT: Error from server (Forbidden): configmaps is forbidden. ALB_RECONCILIATION_ENABLED is not true, so no snapshot is saved; continuing
NEXT
EOF
}

@test "other delete errors without ALB verification still fail" {
  service_context delete
  export LAST_SUCCESSFULLY_APPLIED_ACTION=delete ALB_RECONCILIATION_ENABLED=false
  mock_on kubectl "delete configmap $SNAPSHOT *" --rc 1 --stderr "Unable to connect to the server: dial tcp: i/o timeout"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Unable to connect to the server: dial tcp: i/o timeout
Error: could not delete the last successfully applied snapshot $SNAPSHOT
EOF
}

@test "an unknown LAST_SUCCESSFULLY_APPLIED_ACTION fails" {
  link_context /disputes
  export LAST_SUCCESSFULLY_APPLIED_ACTION=apply

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output "Error: LAST_SUCCESSFULLY_APPLIED_ACTION must be save or delete, got 'apply'"
  assert_calls ''
}

@test "removed paths skip a path whose ALB patterns a kept path still has, and entries without a path" {
  source "$REPO_ROOT/scripts/last_successfully_applied_lib"
  local old new
  old=$(jq -nc '{spec: {rules: [{http: {paths: [{path: "/x/"}, {path: "/y"}, {pathType: "ImplementationSpecific"}, {path: "/z"}, {path: "//"}]}}]}}')
  new=$(jq -nc '{spec: {rules: [{http: {paths: [{path: "/x"}, {path: "/z"}, {path: "/"}]}}]}}')

  run ingress_removed_paths "$old" "$new"

  assert_output '["/y"]'
  run ingress_removed_paths null "$new"
  assert_output '[]'
}

@test "the library defines the snapshot functions without running anything" {
  run bash -c "source '$REPO_ROOT/scripts/last_successfully_applied_lib' && declare -F last_successfully_applied_name last_successfully_applied_ingress_name last_successfully_applied_live_ingress last_successfully_applied_read"

  [[ "$status" -eq 0 ]] || false
  assert_output <<'EOF'
last_successfully_applied_name
last_successfully_applied_ingress_name
last_successfully_applied_live_ingress
last_successfully_applied_read
EOF
  assert_calls ''
}

@test "link, refresh and unlink save the snapshot after the verified apply and the registry update" {
  local workflow
  run yq -r '[.steps[].name] | join(",")' "$REPO_ROOT/workflows/link.yaml"
  assert_output 'find k8s namespace,build context,lease,validate_unique_rule,build_rule,build_ingress,validate_references,apply,add_rule_to_service,last_successfully_applied'
  run yq -r '[.steps[].name] | join(",")' "$REPO_ROOT/workflows/unlink.yaml"
  assert_output 'find k8s namespace,build context,lease,build_template,apply,add_rule_to_service,last_successfully_applied'
  for workflow in link unlink; do
    run yq -r '.steps[] | select(.name == "last_successfully_applied") | [.file, .configuration.LAST_SUCCESSFULLY_APPLIED_ACTION, .configuration.LAST_SUCCESSFULLY_APPLIED_SCOPE, .configuration.LAST_SUCCESSFULLY_APPLIED_REQUIRED // "true"] | join(" ")' "$REPO_ROOT/workflows/$workflow.yaml"
    assert_output '$SERVICE_PATH/scripts/last_successfully_applied save link true'
  done
  run yq -r '[.steps[].name] | join(",")' "$REPO_ROOT/workflows/refresh.yaml"
  assert_output 'validate_unique_rule,add_rule_to_service,last_successfully_applied'
  run yq -r '.steps[] | select(.name == "last_successfully_applied") | .configuration | [.LAST_SUCCESSFULLY_APPLIED_ACTION, .LAST_SUCCESSFULLY_APPLIED_SCOPE, .LAST_SUCCESSFULLY_APPLIED_REQUIRED] | join(" ")' "$REPO_ROOT/workflows/refresh.yaml"
  assert_output 'save link false'
}

@test "create saves the snapshot after the verified apply and delete switches it to delete" {
  run yq -r '[.steps[].name] | join(",")' "$REPO_ROOT/workflows/create.yaml"
  assert_output 'find k8s namespace,build context,lease,set_domain_in_service,build template,apply,last_successfully_applied'
  run yq -r '.steps[] | select(.name == "last_successfully_applied") | [.file, .configuration.LAST_SUCCESSFULLY_APPLIED_ACTION] | join(" ")' "$REPO_ROOT/workflows/create.yaml"
  assert_output '$SERVICE_PATH/scripts/last_successfully_applied save'
  run yq -r '.steps[] | select(.name == "last_successfully_applied") | .configuration.LAST_SUCCESSFULLY_APPLIED_ACTION' "$REPO_ROOT/workflows/delete.yaml"
  assert_output 'delete'
  run yq -r '.steps[] | select(.name == "apply") | .post.configuration.VERIFY_SCOPE' "$REPO_ROOT/workflows/create.yaml"
  assert_output 'all'
}
