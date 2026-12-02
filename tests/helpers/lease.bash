#!/usr/bin/env bash

LEASE_NOW=1792576800

lease_setup() {
  export CLOCK_FILE="$TEST_TMP/clock"
  echo "${1:-$LEASE_NOW}" > "$CLOCK_FILE"
  mkdir -p "$TEST_TMP/bin"
  cat > "$TEST_TMP/bin/date" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == "-u +%s" ]]; then
  cat "$CLOCK_FILE"
  exit 0
fi
exec /bin/date "$@"
EOF
  cat > "$TEST_TMP/bin/sleep" <<'EOF'
#!/usr/bin/env bash
printf 'sleep %s\n' "$*" >> "$CALLS_FILE"
echo $(( $(<"$CLOCK_FILE") + $1 )) > "$CLOCK_FILE"
EOF
  chmod +x "$TEST_TMP/bin/date" "$TEST_TMP/bin/sleep"
  export PATH="$TEST_TMP/bin:$PATH"
}

lease_time() {
  jq -nr --argjson time "$1" '$time | strftime("%Y-%m-%dT%H:%M:%S.000000Z")'
}

lease_json() {
  local holder="$1" renewed="$2" transitions="$3" resource_version="${4:-900}"
  jq -nc --arg name "exposer-$SERVICE_ID" --arg ns "$K8S_NAMESPACE" --arg service_id "$SERVICE_ID" \
    --arg holder "$holder" --arg time "$(lease_time "$renewed")" --argjson transitions "$transitions" --arg rv "$resource_version" '{
    apiVersion: "coordination.k8s.io/v1", kind: "Lease",
    metadata: {name: $name, namespace: $ns, resourceVersion: $rv, labels: {nullplatform: "true", service_id: $service_id},
      managedFields: [{manager: "kubectl-client-side-apply", operation: "Update"}]},
    spec: {holderIdentity: $holder, leaseDurationSeconds: 150, acquireTime: $time, renewTime: $time, leaseTransitions: $transitions}
  }'
}

lease_is() {
  mock_on kubectl "get lease exposer-$SERVICE_ID -n $K8S_NAMESPACE -o json" --stdout "$(lease_json "$@")"
}

lease_missing() {
  mock_on kubectl "get lease exposer-$SERVICE_ID -n $K8S_NAMESPACE -o json" --rc 1 --stderr "Error from server (NotFound): leases.coordination.k8s.io \"exposer-$SERVICE_ID\" not found"
}

lease_call() {
  echo "kubectl get lease exposer-$SERVICE_ID -n $K8S_NAMESPACE -o json"
}
