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

setup() {
  setup_common
  export SERVICE_PATH="$TEST_TMP/service"
  export K8S_NAMESPACE="$NS"
  export VERIFY_SCOPE=all
  export VISIBILITY="internet-facing"
  export ALB_RECONCILIATION_ENABLED="true"
  alb_setup
  lease_setup
  lease_is action-9 "$LEASE_NOW" 3
  STEP="$REPO_ROOT/scripts/restore_ingress"
  VERIFY="$REPO_ROOT/scripts/verify_ingress_reconciliation"
  BUILD_CONTEXT="$REPO_ROOT/scripts/build_service_context"
  OUTPUT_DIR="$SERVICE_PATH/output/spin-public-$SERVICE_ID/restore-ingress-action-9"
  RESTORED_FILE="$OUTPUT_DIR/ingress-$SERVICE_ID-last-successfully-applied.json"

  export CONTEXT
  CONTEXT=$(jq -n --arg domain "$DOMAIN" --arg service_id "$SERVICE_ID" '{
    id: "action-9", slug: "restore-ingress", type: "custom",
    entity_nrn: "organization=1:account=2:namespace=3:application=4",
    service: {id: $service_id, slug: "spin-public", attributes: {domain: $domain, rules: []}},
    link: null,
    tags: {organization: "kwik-e-mart"},
    parameters: {}
  }')

  jq -c '{apiVersion, kind, metadata: {name: .metadata.name, namespace: .metadata.namespace, labels: .metadata.labels, annotations: .metadata.annotations}, spec}' \
    "$ALB_FIXTURES/ingress.json" > "$TEST_TMP/snapshot-ingress.json"
}

snapshot() {
  local filter="${1:-.}"
  mock_on kubectl "get configmap $SNAPSHOT -n $NS -o json" --stdout "$(jq -n --arg name "$SNAPSHOT" --arg ingress "$(jq -c "$filter" "$TEST_TMP/snapshot-ingress.json")" '{
    apiVersion: "v1", kind: "ConfigMap", metadata: {name: $name, resourceVersion: "777"},
    data: {ingress: $ingress, action: "refresh", action_id: "action-1", date: "2026-10-20T15:00:00Z"}
  }')"
}

no_snapshot() {
  mock_on kubectl "get configmap $SNAPSHOT -n $NS -o json" --rc 1 --stderr "Error from server (NotFound): configmaps \"$SNAPSHOT\" not found"
}

live_ingress() {
  local filter="${1:-.}" index
  index=$(find "$TEST_TMP" -maxdepth 1 -name 'live-*.json' | wc -l | tr -d ' ')
  jq "$filter" "$ALB_FIXTURES/ingress.json" > "$TEST_TMP/live-$index.json"
  mock_on kubectl "get ingress $INGRESS *" --stdout-file "$TEST_TMP/live-$index.json"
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

HAND_EDITED='.spec.rules[0].http.paths |= (map(select(.path != "/payments")
  | if .path == "/disputes" then .backend = {service: {name: "d-manual", port: {number: 8080}}} else . end)
  + [{path: "/manual", pathType: "Prefix", backend: {service: {name: "d-manual", port: {number: 8080}}}}])'
SERVICES="d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999 d-1937410075-219004417"
RESTORING="Restoring ingress [$INGRESS] from the snapshot saved by refresh at 2026-10-20T15:00:00Z
Validating the services referenced by the snapshot"
VALID_REFERENCES="✓ $INGRESS /orders → d-2209183344-301928811:8080
✓ $INGRESS /disputes → d-1804970690-217383430:8080
✓ $INGRESS /disputes → d-1804970690-217383999:8080
✓ $INGRESS /payments → d-1937410075-219004417:8080
4 service reference(s) are valid"
SNAPSHOT_CALL="kubectl get configmap $SNAPSHOT -n $NS -o json"
INGRESS_CALL="kubectl get ingress $INGRESS -n $NS -o json --ignore-not-found"
LEASE_CALL="kubectl get lease exposer-$SERVICE_ID -n $NS -o json"

service_calls() {
  local name
  for name in $SERVICES; do
    echo "kubectl get service $name -n $NS -o json"
  done
}

all_paths_rules() {
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "weights": [80, 20]}, {"path": "/payments", "weights": [1]}, {"path": "/pending", "fixed": "404"}]'
}

@test "a hand-edited ingress is restored from the snapshot and verified" {
  snapshot
  services_alive $SERVICES
  live_ingress "$HAND_EDITED"
  live_ingress
  mock_on kubectl 'replace --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS replaced"
  all_paths_rules

  run_step "$VERIFY" "$BUILD_CONTEXT" "$STEP"

  assert_next
  assert_output <<EOF
$RESTORING
$VALID_REFERENCES
Paths that change in ingress [$INGRESS]:
  ~ /disputes: backend or weights differ
  - /manual: not in the snapshot, will be removed
  + /payments: missing from the live ingress
ingress.networking.k8s.io/$INGRESS replaced
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes","/orders","/payments","/pending"] expected present, removed paths ["/manual"] expected absent)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /disputes: weights 20/80
  ✓ /orders: single target group
  ✓ /payments: single target group
  ✓ /pending: fixed response 404
  ✓ /manual: removed from ALB
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully
NEXT
EOF
  assert_calls <<EOF
$SNAPSHOT_CALL
$(service_calls)
$INGRESS_CALL
$LEASE_CALL
kubectl replace --save-config -f $RESTORED_FILE
$LEASE_CALL
$INGRESS_CALL
$(alb_calls)
$(alb_tags_call d00 d10 d11 d20)
EOF
  assert_same "restored ingress" "$(jq -S '.metadata.resourceVersion = "48211934"' "$TEST_TMP/snapshot-ingress.json")" "$(jq -S . "$RESTORED_FILE")"
}

@test "a removed path that stays in the ALB fails the restore at the timeout" {
  export MAX_WAIT_SECONDS=10
  snapshot
  services_alive $SERVICES
  live_ingress "$HAND_EDITED"
  live_ingress
  mock_on kubectl 'replace --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS replaced"
  mock_on kubectl 'get events *' --stdout '{"items": []}'
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "weights": [80, 20]}, {"path": "/payments", "weights": [1]}, {"path": "/pending", "fixed": "404"}, {"path": "/manual", "weights": [1]}]'

  run_step "$VERIFY" "$BUILD_CONTEXT" "$STEP"

  assert_no_next
  assert_output <<EOF
$RESTORING
$VALID_REFERENCES
Paths that change in ingress [$INGRESS]:
  ~ /disputes: backend or weights differ
  - /manual: not in the snapshot, will be removed
  + /payments: missing from the live ingress
ingress.networking.k8s.io/$INGRESS replaced
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes","/orders","/payments","/pending"] expected present, removed paths ["/manual"] expected absent)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /disputes: weights 20/80
  ✓ /orders: single target group
  ✓ /payments: single target group
  ✓ /pending: fixed response 404
  ✗ /manual: still present in ALB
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
$SNAPSHOT_CALL
$(service_calls)
$INGRESS_CALL
$LEASE_CALL
kubectl replace --save-config -f $RESTORED_FILE
$LEASE_CALL
$INGRESS_CALL
$(alb_calls)
$(alb_tags_call d40)
$(alb_tags_call d00 d10 d11 d20)
kubectl get events -n $NS --field-selector involvedObject.name=$INGRESS,involvedObject.kind=Ingress -o json
sleep 10
kubectl get events -n $NS --field-selector involvedObject.name=$INGRESS,involvedObject.kind=Ingress -o json
EOF
}

@test "changed weights are listed and an unchanged ingress reports no path changes" {
  snapshot
  services_alive $SERVICES
  live_ingress '.metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"] |= sub("\"weight\":80"; "\"weight\":50") | .metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"] |= sub("\"weight\":20"; "\"weight\":50")'
  mock_on kubectl 'replace --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$RESTORING
$VALID_REFERENCES
Paths that change in ingress [$INGRESS]:
  ~ /disputes: backend or weights differ
ingress.networking.k8s.io/$INGRESS replaced
NEXT
EOF

  : > "$CALLS_FILE"
  rm -rf "$MOCK_DIR"/kubectl
  lease_is action-9 "$LEASE_NOW" 3
  snapshot
  services_alive $SERVICES
  live_ingress
  mock_on kubectl 'replace --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS replaced"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$RESTORING
$VALID_REFERENCES
Paths that change in ingress [$INGRESS]:
  no path changes
ingress.networking.k8s.io/$INGRESS replaced
NEXT
EOF
}

@test "a snapshot with broken references is not applied and lists them" {
  snapshot
  services_alive d-2209183344-301928811 d-1937410075-219004417
  service_missing d-1804970690-217383430
  service_missing d-1804970690-217383999

  run_step "$VERIFY" "$BUILD_CONTEXT" "$STEP"

  assert_no_next
  assert_output <<EOF
$RESTORING
✓ $INGRESS /orders → d-2209183344-301928811:8080
✗ $INGRESS /disputes → d-1804970690-217383430:8080: service does not exist in namespace $NS
✗ $INGRESS /disputes → d-1804970690-217383999:8080: service does not exist in namespace $NS
✓ $INGRESS /payments → d-1937410075-219004417:8080
2 invalid service reference(s) of 4
Error: the snapshot references services that do not exist or do not expose the port. Run rebuild-ingress to rebuild the ingress from the exposer's links.
The ingress was not changed.
EOF
  assert_calls <<EOF
$SNAPSHOT_CALL
$(service_calls)
EOF
}

@test "without a snapshot the action fails and suggests rebuild-ingress" {
  no_snapshot

  run_step "$VERIFY" "$BUILD_CONTEXT" "$STEP"

  assert_no_next
  assert_output <<EOF
Error: there is no last successfully applied snapshot $SNAPSHOT in namespace $NS. Run rebuild-ingress to rebuild the ingress from the exposer's links.
The ingress was not changed.
EOF
  assert_calls "$SNAPSHOT_CALL"
}

@test "an API error reading the snapshot fails without suggesting rebuild-ingress" {
  mock_on kubectl "get configmap $SNAPSHOT -n $NS -o json" --rc 1 --stderr "Error from server (Forbidden): configmaps \"$SNAPSHOT\" is forbidden"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Error: could not read the last successfully applied snapshot $SNAPSHOT in namespace $NS: Error from server (Forbidden): configmaps "$SNAPSHOT" is forbidden
The ingress was not changed; retry once the cause above is fixed.
EOF
  assert_calls "$SNAPSHOT_CALL"
}

@test "a snapshot without a valid ingress fails and suggests rebuild-ingress" {
  mock_on kubectl "get configmap $SNAPSHOT -n $NS -o json" --stdout '{"kind": "ConfigMap", "data": {"ingress": "not json"}}'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
Error: the snapshot $SNAPSHOT does not hold a valid ingress. Run rebuild-ingress to rebuild the ingress from the exposer's links.
The ingress was not changed.
EOF
  assert_calls "$SNAPSHOT_CALL"
}

@test "a deleted ingress is created from the snapshot" {
  snapshot
  services_alive $SERVICES
  mock_on kubectl "get ingress $INGRESS *" --stdout ''
  mock_on kubectl "get ingress -n $NS -l service_id=$SERVICE_ID -o json" --stdout '{"items": []}'
  mock_on kubectl 'create --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS created"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$RESTORING
$VALID_REFERENCES
Paths that change in ingress [$INGRESS]:
  + /disputes: missing from the live ingress
  + /orders: missing from the live ingress
  + /payments: missing from the live ingress
  + /pending: missing from the live ingress
ingress.networking.k8s.io/$INGRESS created
NEXT
EOF
  assert_calls <<EOF
$SNAPSHOT_CALL
$(service_calls)
$INGRESS_CALL
kubectl get ingress -n $NS -l service_id=$SERVICE_ID -o json
$LEASE_CALL
kubectl create --save-config -f $RESTORED_FILE
$LEASE_CALL
EOF
  assert_same "restored ingress" "$(jq -S . "$TEST_TMP/snapshot-ingress.json")" "$(jq -S . "$RESTORED_FILE")"
}

@test "a replace conflict fails without verifying" {
  snapshot
  services_alive $SERVICES
  live_ingress "$HAND_EDITED"
  mock_on kubectl 'replace --save-config -f *' --rc 1 --stderr "Error from server (Conflict): Operation cannot be fulfilled on ingresses.networking.k8s.io \"$INGRESS\": the object has been modified"

  run_step "$VERIFY" "$BUILD_CONTEXT" "$STEP"

  assert_no_next
  assert_output <<EOF
$RESTORING
$VALID_REFERENCES
Paths that change in ingress [$INGRESS]:
  ~ /disputes: backend or weights differ
  - /manual: not in the snapshot, will be removed
  + /payments: missing from the live ingress
Error from server (Conflict): Operation cannot be fulfilled on ingresses.networking.k8s.io "$INGRESS": the object has been modified
Error: could not replace ingress [$INGRESS]. If it changed meanwhile, run restore-ingress again.
EOF
  assert_calls <<EOF
$SNAPSHOT_CALL
$(service_calls)
$INGRESS_CALL
$LEASE_CALL
kubectl replace --save-config -f $RESTORED_FILE
EOF
}

refused_snapshot() {
  local filter="$1" name
  name=$(jq -r "$filter | .metadata.name" "$TEST_TMP/snapshot-ingress.json")
  snapshot "$filter"
  services_alive $SERVICES
  live_ingress

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
${RESTORING//$INGRESS/$name}
${VALID_REFERENCES//$INGRESS/$name}
Error: the snapshot holds $(jq -r "$filter | \"\(.kind) [\(.metadata.namespace)/\(.metadata.name)]\"" "$TEST_TMP/snapshot-ingress.json"), not this exposer's ingress [$NS/$INGRESS]. The ingress was not changed; run rebuild-ingress.
EOF
  assert_calls <<EOF
$SNAPSHOT_CALL
$(service_calls)
$INGRESS_CALL
EOF
}

@test "a snapshot of another ingress is not applied" {
  refused_snapshot '.metadata.name = "k-8-s-other-public"'
}

@test "a snapshot of an ingress in another namespace is not applied" {
  refused_snapshot '.metadata.namespace = "other"'
}

@test "a snapshot of another kind is not applied" {
  refused_snapshot '.kind = "Service"'
}

@test "a service without a domain attribute fails before reading the snapshot" {
  CONTEXT=$(jq '.service.attributes = {}' <<<"$CONTEXT")

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output "Error: service $SERVICE_ID has no domain in its attributes"
  assert_calls ''
}

@test "the workflow is named after the action slug and verifies after the restore" {
  local workflow="$REPO_ROOT/workflows/restore-ingress.yaml"
  local spec="$REPO_ROOT/specs/service-actions/restore-ingress.json.tpl"

  run yq -r '[.steps[].file] | join(" ")' "$workflow"
  assert_output '$SERVICE_PATH/scripts/fetch_provider_data $SERVICE_PATH/scripts/build_service_context $SERVICE_PATH/scripts/lease $SERVICE_PATH/scripts/restore_ingress'
  run yq -r '.steps[] | select(.name == "restore_ingress") | [.post.file, .post.configuration.VERIFY_SCOPE] | join(" ")' "$workflow"
  assert_output '$SERVICE_PATH/scripts/verify_ingress_reconciliation all'
  run yq -r '.steps[] | select(.name == "restore_ingress") | .output | map(.name) | join(" ")' "$workflow"
  assert_output 'REMOVED_PATHS'
  run bash -c "sed 's/{{ env.Getenv \"SERVICE_SPECIFICATION_ID\" }}/spec-1/' '$spec' | jq -r '[.slug, .type, .service_specification_id] | join(\" \")'"
  assert_output 'restore-ingress custom spec-1'
}

@test "a Lease that expires before the replace stops the restore without touching the ingress" {
  rm -rf "$MOCK_DIR/kubectl"
  lease_is action-9 $((LEASE_NOW - 135)) 3
  snapshot
  services_alive $SERVICES
  live_ingress "$HAND_EDITED"

  run_step "$VERIFY" "$BUILD_CONTEXT" "$STEP"

  assert_no_next
  assert_output <<EOF
$RESTORING
$VALID_REFERENCES
Paths that change in ingress [$INGRESS]:
  ~ /disputes: backend or weights differ
  - /manual: not in the snapshot, will be removed
  + /payments: missing from the live ingress
Error: the Lease exposer-$SERVICE_ID has 15s left and this write needs 20s. Nothing was written; run restore-ingress to return the ingress to the last successfully applied snapshot.
EOF
  assert_calls <<EOF
$SNAPSHOT_CALL
$(service_calls)
$INGRESS_CALL
$LEASE_CALL
EOF
}

@test "with less than MAX_WAIT_SECONDS plus 30s left the Lease is renewed, so the verification waits the full MAX_WAIT_SECONDS" {
  local print_wait="$TEST_TMP/print_wait"
  echo 'echo "MAX_WAIT_SECONDS=$MAX_WAIT_SECONDS"' > "$print_wait"
  export MAX_WAIT_SECONDS=120
  rm -rf "$MOCK_DIR/kubectl"
  lease_is action-9 $((LEASE_NOW - 100)) 3
  snapshot
  services_alive $SERVICES
  live_ingress
  mock_on kubectl 'replace --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS replaced"
  mock_on kubectl 'replace -f *' --stdout "lease.coordination.k8s.io/exposer-$SERVICE_ID replaced"

  run_step "$print_wait" "$BUILD_CONTEXT" "$STEP"

  assert_next
  assert_output <<EOF
$RESTORING
$VALID_REFERENCES
Paths that change in ingress [$INGRESS]:
  no path changes
ingress.networking.k8s.io/$INGRESS replaced
Renewed the Lease exposer-$SERVICE_ID for 150s
MAX_WAIT_SECONDS=120
NEXT
EOF
  run jq -c '[.spec.leaseDurationSeconds, .spec.renewTime, .spec.holderIdentity, has("managedFields")]' "$OUTPUT_DIR/exposer-$SERVICE_ID-renew.json"
  assert_output "[150,\"$(lease_time "$LEASE_NOW")\",\"action-9\",false]"
}
