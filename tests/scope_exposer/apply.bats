#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

SERVICE_ID="4f3fc1da-10bf-47e7-8dd8-b9febc3ddea1"

setup() {
  setup_common
  export OUTPUT_DIR="$TEST_TMP/output" DRY_RUN=false K8S_NAMESPACE=nullplatform SERVICE_ID
  STEP="$REPO_ROOT/scripts/apply"
  mkdir -p "$OUTPUT_DIR"
  echo 'kind: Ingress' > "$OUTPUT_DIR/ingress.yaml"
}

NOT_FOUND="Error from server (NotFound): error when deleting \"ingress.yaml\": ingresses.networking.k8s.io \"k-8-s-spin-public-$SERVICE_ID-public\" not found"
LABEL_CALL="kubectl get ingress -n nullplatform -l service_id=$SERVICE_ID -o name"

@test "apply applies the pending files and moves them to apply/" {
  mock_on kubectl 'apply -f *' --stdout "ingress.networking.k8s.io/exposer configured"

  ACTION=apply run_step "$STEP"

  assert_next
  assert_calls "kubectl apply -f $OUTPUT_DIR/ingress.yaml"
  [[ -f "$OUTPUT_DIR/apply/ingress.yaml" ]] || false
}

@test "delete removes the rendered ingress" {
  mock_on kubectl 'delete -f *' --stdout 'ingress.networking.k8s.io "exposer" deleted'

  ACTION=delete run_step "$STEP"

  assert_next
  assert_calls "kubectl delete -f $OUTPUT_DIR/ingress.yaml"
  [[ -f "$OUTPUT_DIR/delete/ingress.yaml" ]] || false
}

@test "delete of an ingress that is already gone passes, so a failed delete can be retried" {
  mock_on kubectl 'delete -f *' --rc 1 --stderr "$NOT_FOUND"
  mock_on kubectl 'get ingress *' --stdout ''

  ACTION=delete run_step "$STEP"

  assert_next
  assert_output <<EOF
TEMPLATE DIR: $OUTPUT_DIR, ACTION: delete, DRY_RUN: false
kubectl delete $OUTPUT_DIR/ingress.yaml
$NOT_FOUND
The ingress is already deleted
NEXT
EOF
  assert_calls <<EOF
kubectl delete -f $OUTPUT_DIR/ingress.yaml
$LABEL_CALL
EOF
}

@test "delete removes the ingress found by its service_id label when the rendered name does not exist" {
  mock_on kubectl 'delete -f *' --rc 1 --stderr "$NOT_FOUND"
  mock_on kubectl 'get ingress *' --stdout 'ingress.networking.k8s.io/legacy-exposer'
  mock_on kubectl 'delete -n *' --stdout 'ingress.networking.k8s.io "legacy-exposer" deleted'

  ACTION=delete run_step "$STEP"

  assert_next
  assert_calls <<EOF
kubectl delete -f $OUTPUT_DIR/ingress.yaml
$LABEL_CALL
kubectl delete -n nullplatform ingress.networking.k8s.io/legacy-exposer
EOF
}

@test "other delete errors fail" {
  mock_on kubectl 'delete -f *' --rc 1 --stderr 'Unable to connect to the server: dial tcp: i/o timeout'

  ACTION=delete run_step "$STEP"

  assert_no_next
  assert_calls "kubectl delete -f $OUTPUT_DIR/ingress.yaml"
}
