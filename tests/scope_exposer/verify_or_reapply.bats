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
ACTION_KEY="alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"
WEIGHTS_50_50='.metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"] |= (gsub("\"weight\":(80|20)"; "\"weight\":50"))'

setup() {
  setup_common
  lease_setup
  export SERVICE_PATH="$TEST_TMP/service"
  export K8S_NAMESPACE="$NS"
  export VISIBILITY="internet-facing"
  export ALB_RECONCILIATION_ENABLED="true"
  alb_setup
  export ACTION=apply DRY_RUN=false LEASE_ACTION=assert
  STEP="$REPO_ROOT/scripts/verify_or_reapply"
  LEASE_CHECK="$REPO_ROOT/scripts/lease"
  APPLY="$REPO_ROOT/scripts/apply"
  BUILD_CONTEXT="$REPO_ROOT/scripts/build_context"
  OUTPUT_DIR="$SERVICE_PATH/output/spin-public-$SERVICE_ID/refresh-action-1"
  RESTORED_FILE="$OUTPUT_DIR/ingress-$SERVICE_ID-last-successfully-applied.json"
  export INGRESS_FILE="$OUTPUT_DIR/ingress-$SERVICE_ID-1804970690-public.yaml"
  APPLY_CALL="kubectl apply -f $INGRESS_FILE"
  mkdir -p "$OUTPUT_DIR"
  jq "$WEIGHTS_50_50" "$ALB_FIXTURES/ingress.json" > "$INGRESS_FILE"

  export CONTEXT
  CONTEXT=$(jq -n --arg domain "$DOMAIN" --arg service_id "$SERVICE_ID" '{
    id: "action-1", slug: "refresh", type: "custom",
    entity_nrn: "organization=1:account=2:namespace=3:application=4:scope=1804970690",
    service: {id: $service_id, slug: "spin-public", attributes: {domain: $domain, rules: []}},
    link: {id: "link-1", slug: "disputes", attributes: {path: "/disputes"}},
    tags: {scope_id: "1804970690", scope: "disputes"},
    parameters: {}
  }')

  jq -c '{apiVersion, kind, metadata: {name: .metadata.name, namespace: .metadata.namespace, labels: .metadata.labels, annotations: .metadata.annotations}, spec}' \
    "$ALB_FIXTURES/ingress.json" > "$TEST_TMP/snapshot-ingress.json"
}

live_ingress() {
  local filter="${1:-.}" index
  index=$(find "$TEST_TMP" -maxdepth 1 -name 'live-*.json' | wc -l | tr -d ' ')
  jq "$filter" "$ALB_FIXTURES/ingress.json" > "$TEST_TMP/live-$index.json"
  mock_on kubectl "get ingress $INGRESS *" --stdout-file "$TEST_TMP/live-$index.json"
}

snapshot() {
  mock_on kubectl "get configmap $SNAPSHOT -n $NS -o json" --stdout "$(jq -n --arg name "$SNAPSHOT" --arg ingress "$(jq -c . "$TEST_TMP/snapshot-ingress.json")" '{
    apiVersion: "v1", kind: "ConfigMap", metadata: {name: $name, resourceVersion: "777"},
    data: {ingress: $ingress, action: "refresh", action_id: "action-0", token: "2", date: "2026-10-20T15:00:00Z"}
  }')"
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

apply_ok() {
  mock_on kubectl "apply -f $INGRESS_FILE" --stdout "ingress.networking.k8s.io/$INGRESS configured"
}

failure_event() {
  mock_on kubectl 'get events *' --stdout "$(jq -n --arg message "$1" '{items: [{
    type: "Warning", reason: "FailedDeployModel", message: $message,
    lastTimestamp: "2026-10-21T08:00:00Z",
    involvedObject: {kind: "Ingress", resourceVersion: "48211934"}
  }]}')"
}

all_paths_rules() {
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "weights": [80, 20]}, {"path": "/payments", "weights": [1]}, {"path": "/pending", "fixed": "404"}]'
}

SERVICES="d-2209183344-301928811 d-1804970690-217383430 d-1804970690-217383999 d-1937410075-219004417"
LEASE_CALL="kubectl get lease exposer-$SERVICE_ID -n $NS -o json"
INGRESS_CALL="kubectl get ingress $INGRESS -n $NS -o json --ignore-not-found"
SNAPSHOT_CALL="kubectl get configmap $SNAPSHOT -n $NS -o json"
NOT_RENEWED="Error: could not renew the Lease exposer-$SERVICE_ID; another action may have taken it"
EVENTS_CALL="kubectl get events -n $NS --field-selector involvedObject.name=$INGRESS,involvedObject.kind=Ingress -o json"

EVENT_MESSAGE="Failed deploy model due to operation error Elastic Load Balancing v2: ModifyRule, target group of action bg-deployment-1804970690 is not ready"
WAITING_DISPUTES="Waiting for ingress [$INGRESS] reconciliation (paths [\"/disputes\"] expected present)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN"
MISMATCH="  ✗ /disputes: weights mismatch: expected=50/50 actual=20/80
    - /disputes, /disputes/*: won by 443:2 (this ingress)
⚠ The ALB does not reflect the expected rules yet
ALB validation incomplete, checking Kubernetes events..."
FAILED_DISPUTES="$WAITING_DISPUTES
$MISMATCH
✗ The ingress could not be reconciled
  - [FailedDeployModel] $EVENT_MESSAGE
The change to the ingress failed"
RESTORING="Re-applying the last successfully applied snapshot $SNAPSHOT
Restoring ingress [$INGRESS] from the snapshot saved by refresh at 2026-10-20T15:00:00Z
Validating the services referenced by the snapshot"
CHANGES="Paths that change in ingress [$INGRESS]:
  ~ /disputes: backend or weights differ"
VALID_REFERENCES="✓ $INGRESS /orders → d-2209183344-301928811:8080
✓ $INGRESS /disputes → d-1804970690-217383430:8080
✓ $INGRESS /disputes → d-1804970690-217383999:8080
✓ $INGRESS /payments → d-1937410075-219004417:8080
4 service reference(s) are valid"

applied() {
  echo "TEMPLATE DIR: $OUTPUT_DIR, ACTION: apply, DRY_RUN: false"
  echo "kubectl apply $INGRESS_FILE"
  echo "ingress.networking.k8s.io/$INGRESS configured"
}

service_calls() {
  local name
  for name in $SERVICES; do
    echo "kubectl get service $name -n $NS -o json"
  done
}

renew_call() {
  echo "kubectl replace -f $OUTPUT_DIR/exposer-$SERVICE_ID-renew.json"
}

failed_change_calls() {
  cat <<EOF
$LEASE_CALL
$APPLY_CALL
$LEASE_CALL
$INGRESS_CALL
$(alb_calls)
$(alb_tags_call d10 d11)
$EVENTS_CALL
EOF
}

@test "a verified change passes without touching the snapshot" {
  apply_ok
  lease_is action-1 "$LEASE_NOW" 3
  live_ingress "$WEIGHTS_50_50"
  https_rules "$DOMAIN" '[{"path": "/disputes", "weights": [50, 50]}]'

  run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_next
  assert_output <<EOF
$(applied)
$WAITING_DISPUTES
  ✓ /disputes: weights 50/50
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully
NEXT
EOF
  assert_calls <<EOF
$LEASE_CALL
$APPLY_CALL
$LEASE_CALL
$INGRESS_CALL
$(alb_calls)
$(alb_tags_call d00 d01)
EOF
}

@test "a failed verification re-applies the snapshot, verifies it and fails" {
  apply_ok
  lease_is action-1 "$LEASE_NOW" 3
  live_ingress "$WEIGHTS_50_50"
  live_ingress "$WEIGHTS_50_50"
  live_ingress
  all_paths_rules
  failure_event "$EVENT_MESSAGE"
  snapshot
  services_alive $SERVICES
  mock_on kubectl 'replace --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS replaced"

  run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_no_next
  assert_output <<EOF
$(applied)
$FAILED_DISPUTES
$RESTORING
$VALID_REFERENCES
$CHANGES
ingress.networking.k8s.io/$INGRESS replaced
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes","/orders","/payments","/pending"] expected present)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /disputes: weights 20/80
  ✓ /orders: single target group
  ✓ /payments: single target group
  ✓ /pending: fixed response 404
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully
Error: the change failed; the last successfully applied snapshot was re-applied and verified, so the ingress is back to its last successfully applied state.
EOF
  assert_calls <<EOF
$(failed_change_calls)
$LEASE_CALL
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
  assert_same "re-applied ingress" "$(jq -S '.metadata.resourceVersion = "48211934"' "$TEST_TMP/snapshot-ingress.json")" "$(jq -S . "$RESTORED_FILE")"
}

@test "a path the re-apply removes is verified absent from the ALB" {
  local with_new="$WEIGHTS_50_50 | .spec.rules[0].http.paths += [{path: \"/new\", pathType: \"Prefix\", backend: {service: {name: \"bg-deployment-1804970690\", port: {name: \"use-annotation\"}}}}]"
  apply_ok
  lease_is action-1 "$LEASE_NOW" 3
  live_ingress "$with_new"
  live_ingress "$with_new"
  live_ingress
  all_paths_rules
  failure_event "$EVENT_MESSAGE"
  snapshot
  services_alive $SERVICES
  mock_on kubectl 'replace --save-config -f *' --stdout "ingress.networking.k8s.io/$INGRESS replaced"

  run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_no_next
  assert_output <<EOF
$(applied)
$FAILED_DISPUTES
$RESTORING
$VALID_REFERENCES
$CHANGES
  - /new: not in the snapshot, will be removed
ingress.networking.k8s.io/$INGRESS replaced
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes","/orders","/payments","/pending"] expected present, removed paths ["/new"] expected absent)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /disputes: weights 20/80
  ✓ /orders: single target group
  ✓ /payments: single target group
  ✓ /pending: fixed response 404
  ✓ /new: removed from ALB
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully
Error: the change failed; the last successfully applied snapshot was re-applied and verified, so the ingress is back to its last successfully applied state.
EOF
  assert_calls <<EOF
$(failed_change_calls)
$LEASE_CALL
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
}

@test "a snapshot that references a deleted service is not re-applied and suggests rebuild-ingress" {
  apply_ok
  lease_is action-1 "$LEASE_NOW" 3
  live_ingress "$WEIGHTS_50_50"
  all_paths_rules
  failure_event "$EVENT_MESSAGE"
  snapshot
  services_alive d-2209183344-301928811 d-1804970690-217383430 d-1937410075-219004417
  service_missing d-1804970690-217383999

  run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_no_next
  assert_output <<EOF
$(applied)
$FAILED_DISPUTES
$RESTORING
✓ $INGRESS /orders → d-2209183344-301928811:8080
✓ $INGRESS /disputes → d-1804970690-217383430:8080
✗ $INGRESS /disputes → d-1804970690-217383999:8080: service does not exist in namespace $NS
✓ $INGRESS /payments → d-1937410075-219004417:8080
1 invalid service reference(s) of 4
Error: the snapshot references services that do not exist or do not expose the port. Run rebuild-ingress to rebuild the ingress from the exposer's links.
The last successfully applied snapshot was not re-applied; the ingress keeps the change that failed.
EOF
  assert_calls <<EOF
$(failed_change_calls)
$LEASE_CALL
$SNAPSHOT_CALL
$(service_calls)
EOF
}

@test "without a snapshot the failed change is kept and rebuild-ingress is suggested" {
  apply_ok
  lease_is action-1 "$LEASE_NOW" 3
  live_ingress "$WEIGHTS_50_50"
  all_paths_rules
  failure_event "$EVENT_MESSAGE"
  mock_on kubectl "get configmap $SNAPSHOT -n $NS -o json" --rc 1 --stderr "Error from server (NotFound): configmaps \"$SNAPSHOT\" not found"

  run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_no_next
  assert_output <<EOF
$(applied)
$FAILED_DISPUTES
Re-applying the last successfully applied snapshot $SNAPSHOT
Error: there is no last successfully applied snapshot $SNAPSHOT in namespace $NS. Run rebuild-ingress to rebuild the ingress from the exposer's links.
The last successfully applied snapshot was not re-applied; the ingress keeps the change that failed.
EOF
  assert_calls <<EOF
$(failed_change_calls)
$LEASE_CALL
$SNAPSHOT_CALL
EOF
}

@test "with less than 40s left and a Lease that cannot be renewed the re-apply is skipped and restore-ingress is suggested" {
  apply_ok
  lease_is action-1 $((LEASE_NOW - 115)) 3
  mock_on kubectl 'replace -f *' --stdout "lease.coordination.k8s.io/exposer-$SERVICE_ID replaced"
  mock_on kubectl 'replace -f *' --rc 1 --stderr "Error from server (Conflict): Operation cannot be fulfilled on leases.coordination.k8s.io \"exposer-$SERVICE_ID\": the object has been modified"
  live_ingress "$WEIGHTS_50_50"
  all_paths_rules
  failure_event "$EVENT_MESSAGE"

  run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_no_next
  assert_output <<EOF
$(applied)
Renewed the Lease exposer-$SERVICE_ID for 150s
$FAILED_DISPUTES
$NOT_RENEWED
The last successfully applied snapshot was not re-applied; run restore-ingress to return the ingress to it.
EOF
  assert_calls <<EOF
$(failed_change_calls | sed "3a\\
$LEASE_CALL\\
$(renew_call)
")
$LEASE_CALL
$LEASE_CALL
$(renew_call)
EOF
}

@test "a Lease that expires before the apply fails without applying and suggests restore-ingress" {
  lease_is action-1 $((LEASE_NOW - 140)) 3

  run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_no_next
  assert_output "Error: the Lease exposer-$SERVICE_ID has 10s left and this write needs 20s. Nothing was written; run restore-ingress to return the ingress to the last successfully applied snapshot."
  assert_calls "$LEASE_CALL"
}

@test "the Lease is renewed so the verification waits the full MAX_WAIT_SECONDS" {
  local elapsed polls="" reads=""
  export MAX_WAIT_SECONDS=60
  apply_ok
  lease_is action-1 $((LEASE_NOW - 70)) 3
  mock_on kubectl 'replace -f *' --stdout "lease.coordination.k8s.io/exposer-$SERVICE_ID replaced"
  mock_on kubectl 'replace -f *' --rc 1 --stderr "Error from server (Conflict): Operation cannot be fulfilled on leases.coordination.k8s.io \"exposer-$SERVICE_ID\": the object has been modified"
  live_ingress "$WEIGHTS_50_50"
  all_paths_rules
  mock_on kubectl 'get events *' --stdout '{"items": []}'
  for elapsed in 0 10 20 30 40 50; do
    polls+="Checking domain: $DOMAIN"$'\n'"$MISMATCH"$'\n'"Waiting for ALB reconciliation... (${elapsed}s/60s)"$'\n'
    reads+="$(alb_tags_call d10 d11)"$'\n'"$EVENTS_CALL"$'\n'"sleep 10"$'\n'
    if (( elapsed < 50 )); then
      reads+="$(alb_calls | tail -n +2)"$'\n'
    fi
  done

  run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_no_next
  assert_output <<EOF
$(applied)
Renewed the Lease exposer-$SERVICE_ID for 90s
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes"] expected present)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
${polls}✗ Timeout waiting for ingress reconciliation after 60 seconds

Diagnostic information:
1. Check ALB Ingress Controller logs:
   kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller

2. Check ingress status:
   kubectl describe ingress $INGRESS -n $NS

3. Recent events:
   none
The change to the ingress failed
$NOT_RENEWED
The last successfully applied snapshot was not re-applied; run restore-ingress to return the ingress to it.
EOF
  assert_calls <<EOF
$LEASE_CALL
$APPLY_CALL
$LEASE_CALL
$LEASE_CALL
$(renew_call)
$INGRESS_CALL
$(alb_calls)
${reads}$EVENTS_CALL
$LEASE_CALL
$LEASE_CALL
$(renew_call)
EOF
}

@test "unlink verifies that its paths left the ALB" {
  export RECONCILIATION_EXPECTATION=absent
  CONTEXT=$(jq '.type = "delete" | .slug = "delete"' <<<"$CONTEXT")
  OUTPUT_DIR="$SERVICE_PATH/output/spin-public-$SERVICE_ID/delete-action-1"
  mkdir -p "$OUTPUT_DIR"
  mv "$INGRESS_FILE" "$OUTPUT_DIR/"
  INGRESS_FILE="$OUTPUT_DIR/$(basename "$INGRESS_FILE")"
  apply_ok
  lease_is action-1 "$LEASE_NOW" 3
  live_ingress 'del(.spec.rules[0].http.paths[1])'
  https_rules "$DOMAIN" '[{"path": "/orders", "weights": [1]}]'

  run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_next
  assert_output <<EOF
$(applied)
Waiting for ingress [$INGRESS] reconciliation (paths ["/disputes"] expected absent)...
Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]
Checking domain: $DOMAIN
  ✓ /disputes: removed from ALB
✓ All expected rules are reconciled in ALB
✓ ALB configuration validated successfully
NEXT
EOF
}

@test "with VERIFY_OR_REAPPLY_RESTORE false a failed verification fails without re-applying" {
  apply_ok
  lease_is action-1 "$LEASE_NOW" 3
  live_ingress "$WEIGHTS_50_50"
  all_paths_rules
  failure_event "$EVENT_MESSAGE"

  VERIFY_OR_REAPPLY_RESTORE=false run_step "$STEP" "$BUILD_CONTEXT" "$LEASE_CHECK" "$APPLY"

  assert_no_next
  assert_output <<EOF
$(applied)
$(sed '$d' <<<"$FAILED_DISPUTES")
EOF
  assert_calls "$(failed_change_calls)"
}

@test "create verifies through verify_or_reapply without re-applying, so its wait also fits the Lease" {
  run yq -r '.steps[] | select(.name == "apply") | [.post.file, .post.configuration.IS_SERVICE_CREATION, .post.configuration.VERIFY_OR_REAPPLY_RESTORE] | join(" ")' "$REPO_ROOT/workflows/create.yaml"
  assert_output '$SERVICE_PATH/scripts/verify_or_reapply true false'
}

@test "the sync bundle polls a refresh up to EXPOSER_ACTION_WAIT_SECONDS" {
  run yq '.configuration.EXPOSER_ACTION_WAIT_SECONDS' "$REPO_ROOT/custom-scope-override/values.yaml"
  assert_output 1050
  run grep -cF 'EXPOSER_ACTION_WAIT_SECONDS=${EXPOSER_ACTION_WAIT_SECONDS-1050}' "$REPO_ROOT/custom-scope-override/deployment/sync_exposer"
  assert_output 1
}
