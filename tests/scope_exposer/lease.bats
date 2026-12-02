#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'
load '../helpers/lease'

SERVICE_ID="4f3fc1da-10bf-47e7-8dd8-b9febc3ddea1"
LEASE="exposer-$SERVICE_ID"

setup() {
  setup_common
  lease_setup
  export SERVICE_PATH="$TEST_TMP/service"
  export K8S_NAMESPACE="nullplatform"
  export ALB_NAME="k8s-nullplatform-internet-facing"
  export VISIBILITY="internet-facing"
  export LEASE_ACTION="acquire"
  STEP="$REPO_ROOT/scripts/lease"
  BUILD_CONTEXT="$REPO_ROOT/scripts/build_context"
  OUTPUT_DIR="$SERVICE_PATH/output/spin-public-$SERVICE_ID/refresh-action-2"
  ACQUIRE_FILE="$OUTPUT_DIR/$LEASE-acquire.json"
  RELEASE_FILE="$OUTPUT_DIR/$LEASE-release.json"
  PRINT_TOKEN="$TEST_TMP/print_token"
  echo 'echo "LEASE_TOKEN=$LEASE_TOKEN"' > "$PRINT_TOKEN"

  export CONTEXT
  CONTEXT=$(jq -n --arg service_id "$SERVICE_ID" '{
    id: "action-2", slug: "refresh", type: "custom",
    service: {id: $service_id, slug: "spin-public", attributes: {domain: "api.dev.spin.example.com", rules: []}},
    link: {id: "link-1", slug: "disputes", attributes: {path: "/disputes"}},
    tags: {scope_id: "1804970690", scope: "disputes"},
    parameters: {}
  }')
}

taken_lease() {
  local transitions="$1" time="$2" resource_version="${3-900}"
  jq -nS --arg name "$LEASE" --arg service_id "$SERVICE_ID" --arg time "$(lease_time "$time")" --argjson transitions "$transitions" --arg rv "$resource_version" '{
    apiVersion: "coordination.k8s.io/v1", kind: "Lease",
    metadata: ({name: $name, namespace: "nullplatform", labels: {nullplatform: "true", service_id: $service_id}}
      + (if $rv == "" then {} else {resourceVersion: $rv} end)),
    spec: {holderIdentity: "action-2", leaseDurationSeconds: 150, acquireTime: $time, renewTime: $time, leaseTransitions: $transitions}
  }'
}

replace_ok() {
  mock_on kubectl 'replace -f *' --stdout "lease.coordination.k8s.io/$LEASE replaced"
}

GET_CALL="kubectl get lease $LEASE -n nullplatform -o json"

release_calls() {
  echo "$GET_CALL"
  echo "kubectl replace -f $RELEASE_FILE"
}

@test "a missing Lease is created for the action with token 1 and released on exit" {
  lease_missing
  lease_is action-2 "$LEASE_NOW" 1 901
  mock_on kubectl 'create -f *' --stdout "lease.coordination.k8s.io/$LEASE created"
  replace_ok

  run_step "$PRINT_TOKEN" "$BUILD_CONTEXT" "$STEP"

  assert_next
  assert_output <<EOF
✓ Took the Lease $LEASE for 150s (token 1)
LEASE_TOKEN=1
NEXT
EOF
  assert_calls <<EOF
$GET_CALL
kubectl create -f $ACQUIRE_FILE
$(release_calls)
EOF
  assert_same "created Lease" "$(taken_lease 1 "$LEASE_NOW" '')" "$(jq -S . "$ACQUIRE_FILE")"
  assert_same "released Lease" "$(lease_json action-2 "$LEASE_NOW" 1 901 | jq -S 'del(.metadata.managedFields) | .spec.holderIdentity = ""')" "$(jq -S . "$RELEASE_FILE")"
}

@test "the second of two concurrent refreshes waits for the first and takes the Lease when it is released" {
  lease_is action-1 $((LEASE_NOW - 20)) 3
  lease_is action-1 $((LEASE_NOW - 20)) 3
  lease_is "" $((LEASE_NOW - 20)) 3 905
  lease_is action-2 $((LEASE_NOW + 10)) 4 906
  replace_ok

  run_step "$PRINT_TOKEN" "$BUILD_CONTEXT" "$STEP"

  assert_next
  assert_output <<EOF
The Lease $LEASE is held by action action-1 for 130s more; waiting up to 180s
✓ Took the Lease $LEASE for 150s (token 4)
LEASE_TOKEN=4
NEXT
EOF
  assert_calls <<EOF
$GET_CALL
sleep 5
$GET_CALL
sleep 5
$GET_CALL
kubectl replace -f $ACQUIRE_FILE
$(release_calls)
EOF
  assert_same "taken Lease" "$(taken_lease 4 $((LEASE_NOW + 10)) 905)" "$(jq -S . "$ACQUIRE_FILE")"
}

@test "a Lease held by a dead action is taken once its 150s expire" {
  local i waits=""
  for i in $(seq 0 28); do
    lease_is action-1 $((LEASE_NOW - 10)) 7
  done
  lease_is action-2 $((LEASE_NOW + 140)) 8 901
  replace_ok
  for i in $(seq 1 28); do
    waits+="$GET_CALL"$'\n'"sleep 5"$'\n'
  done

  run_step "$PRINT_TOKEN" "$BUILD_CONTEXT" "$STEP"

  assert_next
  assert_output <<EOF
The Lease $LEASE is held by action action-1 for 140s more; waiting up to 180s
The Lease $LEASE held by action action-1 expired 0s ago; taking it
✓ Took the Lease $LEASE for 150s (token 8)
LEASE_TOKEN=8
NEXT
EOF
  assert_calls <<EOF
${waits}$GET_CALL
kubectl replace -f $ACQUIRE_FILE
$(release_calls)
EOF
  assert_same "taken Lease" "$(taken_lease 8 $((LEASE_NOW + 140)))" "$(jq -S . "$ACQUIRE_FILE")"
}

@test "a conflict taking the Lease reads it again and retries" {
  lease_is "" $((LEASE_NOW - 300)) 2 900
  lease_is "" $((LEASE_NOW - 300)) 3 902
  lease_is action-2 "$LEASE_NOW" 4 903
  mock_on kubectl 'replace -f *' --rc 1 --stderr "Error from server (Conflict): Operation cannot be fulfilled on leases.coordination.k8s.io \"$LEASE\": the object has been modified; please apply your changes to the latest version and try again"
  replace_ok

  run_step "$PRINT_TOKEN" "$BUILD_CONTEXT" "$STEP"

  assert_next
  assert_output <<EOF
The Lease $LEASE changed meanwhile; reading it again
✓ Took the Lease $LEASE for 150s (token 4)
LEASE_TOKEN=4
NEXT
EOF
  assert_calls <<EOF
$GET_CALL
kubectl replace -f $ACQUIRE_FILE
$GET_CALL
kubectl replace -f $ACQUIRE_FILE
$(release_calls)
EOF
  assert_same "taken Lease" "$(taken_lease 4 "$LEASE_NOW" 902)" "$(jq -S . "$ACQUIRE_FILE")"
}

@test "a Lease created by another action meanwhile is read again, and an expired wait fails without writing" {
  export EXPOSER_LEASE_WAIT_SECONDS=0
  lease_missing
  lease_is action-1 "$LEASE_NOW" 1
  mock_on kubectl 'create -f *' --rc 1 --stderr "Error from server (AlreadyExists): leases.coordination.k8s.io \"$LEASE\" already exists"

  run_step "$PRINT_TOKEN" "$BUILD_CONTEXT" "$STEP"

  assert_no_next
  assert_output <<EOF
The Lease $LEASE was created by another action meanwhile; reading it again
Error: the Lease $LEASE is still held by action action-1 after 0s (EXPOSER_LEASE_WAIT_SECONDS). Nothing was changed; retry when that action ends.
EOF
  assert_calls <<EOF
$GET_CALL
kubectl create -f $ACQUIRE_FILE
$GET_CALL
EOF
}

@test "waiting longer than EXPOSER_LEASE_WAIT_SECONDS fails without writing" {
  export EXPOSER_LEASE_WAIT_SECONDS=10
  lease_is action-1 "$LEASE_NOW" 5

  run_step "$PRINT_TOKEN" "$BUILD_CONTEXT" "$STEP"

  assert_no_next
  assert_output <<EOF
The Lease $LEASE is held by action action-1 for 150s more; waiting up to 10s
Error: the Lease $LEASE is still held by action action-1 after 10s (EXPOSER_LEASE_WAIT_SECONDS). Nothing was changed; retry when that action ends.
EOF
  assert_calls <<EOF
$GET_CALL
sleep 5
$GET_CALL
sleep 5
$GET_CALL
EOF
}

@test "an API error reading the Lease fails" {
  mock_on kubectl "get lease $LEASE -n nullplatform -o json" --rc 1 --stderr "Error from server (Forbidden): leases.coordination.k8s.io \"$LEASE\" is forbidden"

  run_step "$PRINT_TOKEN" "$BUILD_CONTEXT" "$STEP"

  assert_no_next
  assert_output <<EOF
Error from server (Forbidden): leases.coordination.k8s.io "$LEASE" is forbidden
Error: could not read the Lease $LEASE in namespace nullplatform
EOF
  assert_calls "$GET_CALL"
}

@test "the trap releases the Lease when a later step fails" {
  local failing="$TEST_TMP/failing_step"
  echo 'echo "step failed"; return 1' > "$failing"
  lease_is "" $((LEASE_NOW - 300)) 6
  lease_is action-2 "$LEASE_NOW" 7 901
  replace_ok

  run_step "$failing" "$BUILD_CONTEXT" "$STEP"

  assert_no_next
  [[ "$status" -ne 0 ]] || false
  assert_output <<EOF
✓ Took the Lease $LEASE for 150s (token 7)
step failed
EOF
  assert_calls <<EOF
$GET_CALL
kubectl replace -f $ACQUIRE_FILE
$(release_calls)
EOF
  assert_same "released Lease" "$(lease_json action-2 "$LEASE_NOW" 7 901 | jq -S 'del(.metadata.managedFields) | .spec.holderIdentity = ""')" "$(jq -S . "$RELEASE_FILE")"
}

@test "a Lease another action took after it expired is not released" {
  lease_missing
  lease_is action-3 "$LEASE_NOW" 2
  mock_on kubectl 'create -f *' --stdout "lease.coordination.k8s.io/$LEASE created"

  run_step "$PRINT_TOKEN" "$BUILD_CONTEXT" "$STEP"

  assert_next
  assert_output <<EOF
✓ Took the Lease $LEASE for 150s (token 1)
LEASE_TOKEN=1
NEXT
EOF
  assert_calls <<EOF
$GET_CALL
kubectl create -f $ACQUIRE_FILE
$GET_CALL
EOF
}

@test "exposer delete removes the Lease" {
  export LEASE_ACTION=delete
  mock_on kubectl "delete lease $LEASE *" --stdout "lease.coordination.k8s.io \"$LEASE\" deleted"

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
lease.coordination.k8s.io "$LEASE" deleted
NEXT
EOF
  assert_calls "kubectl delete lease $LEASE -n nullplatform --ignore-not-found"
}

@test "invalid LEASE_ACTION and EXPOSER_LEASE_WAIT_SECONDS fail before reading the Lease" {
  LEASE_ACTION=take run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output "Error: LEASE_ACTION must be acquire, assert or delete, got 'take'"

  EXPOSER_LEASE_WAIT_SECONDS=3m run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output "Error: EXPOSER_LEASE_WAIT_SECONDS must be a whole number of seconds, got '3m'"
  assert_calls ''
}

@test "every workflow that writes the ingress takes the Lease right after the context, before reading it" {
  local workflow names
  for workflow in link unlink create restore-ingress rebuild-ingress; do
    names=$(yq -r '[.steps[].name] | join(",")' "$REPO_ROOT/workflows/$workflow.yaml")
    [[ "$names" == "find k8s namespace,build context,lease,"* ]] || false
    run yq -r '.steps[] | select(.name == "lease") | [.file, .configuration.LEASE_ACTION] | join(" ")' "$REPO_ROOT/workflows/$workflow.yaml"
    assert_output '$SERVICE_PATH/scripts/lease acquire'
  done
  run yq -r '.include[]' "$REPO_ROOT/workflows/refresh.yaml"
  assert_output '$SERVICE_PATH/workflows/link.yaml'
  run yq -r '[.steps[].name] | join(",")' "$REPO_ROOT/workflows/delete.yaml"
  assert_output 'apply,last_successfully_applied,delete lease'
  run yq -r '.steps[-1] | [.file, .configuration.LEASE_ACTION] | join(" ")' "$REPO_ROOT/workflows/delete.yaml"
  assert_output '$SERVICE_PATH/scripts/lease delete'
}

@test "link, refresh and unlink check the Lease before the apply step and verify or re-apply in its post" {
  local workflow
  for workflow in link unlink; do
    run yq -r '.steps[] | select(.name == "apply") | [.file, .configuration.ACTION, .configuration.DRY_RUN, .pre.name, .pre.file, .pre.configuration.LEASE_ACTION, .post.name, .post.file] | join(" ")' "$REPO_ROOT/workflows/$workflow.yaml"
    assert_output '$SERVICE_PATH/scripts/apply apply false lease_check $SERVICE_PATH/scripts/lease assert wait ingress_reconciliation $SERVICE_PATH/scripts/verify_or_reapply'
  done
}

@test "assert passes with 20s left and fails without writing below that" {
  export LEASE_ACTION=assert
  lease_is action-2 $((LEASE_NOW - 130)) 3

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output 'NEXT'
  assert_calls "$(lease_call)"

  : > "$CALLS_FILE"
  rm -rf "$MOCK_DIR/kubectl"
  lease_is action-2 $((LEASE_NOW - 131)) 3

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output "Error: the Lease exposer-$SERVICE_ID has 19s left and this write needs 20s. Nothing was written; run restore-ingress to return the ingress to the last successfully applied snapshot."
  assert_calls "$(lease_call)"
}
