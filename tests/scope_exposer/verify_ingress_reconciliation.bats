#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

FIXTURES="$BATS_TEST_DIRNAME/fixtures/verify_ingress_reconciliation"
DOMAIN="api.dev.spin.example.com"
SERVICE_ID="4f3fc1da-10bf-47e7-8dd8-b9febc3ddea1"
ALB_ARN="arn:aws:elasticloadbalancing:us-east-1:111122223333:loadbalancer/app/k8s-nullplatform-internet-facing/50dc6c495c0c9188"

setup() {
  setup_common
  export SERVICE_PATH="$TEST_TMP/service"
  export K8S_NAMESPACE="nullplatform"
  export ALB_NAME="k8s-nullplatform-internet-facing"
  export VISIBILITY="internet-facing"
  export AWS_REGION="us-east-1"
  export ALB_RECONCILIATION_ENABLED="true"
  STEP="$REPO_ROOT/scripts/verify_ingress_reconciliation"
  BUILD_CONTEXT="$REPO_ROOT/scripts/build_context"

  mock_on aws 'elbv2 describe-load-balancers*' --stdout "$ALB_ARN"
  mock_on aws 'elbv2 describe-listeners*' --stdout-file "$FIXTURES/describe-listeners.json"
  mock_on aws 'elbv2 describe-rules --listener-arn *7a1c3e5b9d2f4a60 *' --stdout-file "$FIXTURES/describe-rules-http.json"
}

link_context() {
  local type="$1" slug="$2" path="$3"
  export CONTEXT
  CONTEXT=$(jq -n --arg type "$type" --arg slug "$slug" --arg path "$path" --arg domain "$DOMAIN" --arg service_id "$SERVICE_ID" '{
    id: "action-1", slug: $slug, type: $type,
    entity_nrn: "organization=1:account=2:namespace=3:application=4:scope=1804970690",
    service: {id: $service_id, slug: "spin-public", attributes: {
      domain: $domain,
      rules: [{path: "/orders", scope: "orders"}, {path: "/disputes", scope: "disputes"}, {path: "/payments", scope: "payments"}]
    }},
    link: {id: "link-1", slug: "disputes", attributes: {path: $path}},
    tags: {scope_id: "1804970690", scope: "disputes"},
    parameters: {}
  }')
}

service_creation_context() {
  export CONTEXT
  CONTEXT=$(jq -n --arg domain "$DOMAIN" --arg service_id "$SERVICE_ID" '{
    id: "action-1", slug: "create", type: "create",
    service: {id: $service_id, slug: "spin-public", attributes: {}},
    parameters: {domain: $domain}
  }')
}

service_delete_context() {
  export CONTEXT
  CONTEXT=$(jq -n --arg domain "$DOMAIN" --arg service_id "$SERVICE_ID" '{
    id: "action-1", slug: "delete", type: "delete",
    service: {id: $service_id, slug: "spin-public", attributes: {domain: $domain}},
    parameters: {}
  }')
  CREATE_POST="$TEST_TMP/create-post-configuration"
  echo 'export IS_SERVICE_CREATION=true' > "$CREATE_POST"
}

ingress() {
  local filter="${1:-.}"
  jq "$filter" "$FIXTURES/ingress.json" > "$TEST_TMP/ingress.json"
  mock_on kubectl 'get ingress *' --stdout-file "$TEST_TMP/ingress.json"
}

events() {
  local reason="${1:-}"
  if [[ -z "$reason" ]]; then
    mock_on kubectl 'get events*' --stdout '{"items":[]}'
    return
  fi
  mock_on kubectl 'get events*' --stdout "$(jq -n --arg reason "$reason" '{items: [{
    type: "Normal", reason: $reason, message: "Successfully reconciled",
    lastTimestamp: "2026-10-16T18:00:00Z",
    involvedObject: {kind: "Ingress", resourceVersion: "48211934"}
  }]}')"
}

failure_events() {
  mock_on kubectl 'get events*' --stdout "$(jq -n --argjson messages "$1" '{items: [$messages[] | {
    type: "Warning", reason: (.reason // "FailedBuildModel"), message: .message,
    lastTimestamp: "2026-10-16T18:00:00Z",
    involvedObject: {kind: "Ingress", resourceVersion: "48211934"}
  }]}')"
}

listener_rules() {
  local listener="$1" prefix="$2"
  jq -n --arg domain "$DOMAIN" --arg listener "$listener" --arg prefix "$prefix" --arg ingress "$INGRESS" --argjson specs "$3" '
    def arn($kind; $id): "arn:aws:elasticloadbalancing:us-east-1:111122223333:\($kind)/app/k8s-nullplatform-internet-facing/50dc6c495c0c9188/\($listener)/\($id)";
    def action($i):
      if .fixed then {Type: "fixed-response", Order: 1, FixedResponseConfig: {StatusCode: .fixed, ContentType: "text/plain"}}
      elif .redirect then {Type: "redirect", Order: 1, RedirectConfig: {Protocol: "HTTPS", Port: "443", Host: "#{host}", Path: "/#{path}", Query: "#{query}", StatusCode: "HTTP_301"}}
      else [.weights | to_entries[] | {TargetGroupArn: "arn:aws:elasticloadbalancing:us-east-1:111122223333:targetgroup/k8s-nullplat-\($prefix)\($i)\(.key)/0123456789abcdef", Weight: .value}] as $groups
        | {Type: "forward", Order: 1, ForwardConfig: {TargetGroups: $groups, TargetGroupStickinessConfig: {Enabled: false}}}
          + (if ($groups | length) == 1 then {TargetGroupArn: $groups[0].TargetGroupArn} else {} end)
      end;
    [$specs | to_entries[] | .key as $i | .value
      | (.patterns // if .path == "/" then ["/*"] else [.path, .path + "/*"] end) as $patterns
      | {RuleArn: arn("listener-rule"; "rule\($i)"), Priority: "\(.priority // ($i + 1))",
         Conditions: ([
           {Field: "host-header", Values: [$domain], HostHeaderConfig: {Values: [$domain]}},
           {Field: "path-pattern", Values: $patterns, PathPatternConfig: {Values: $patterns}}
         ] + [.header // empty | {Field: ., Values: ["x"]}]),
         Actions: [action($i)], IsDefault: false, Transforms: [],
         Owner: (.owner // $ingress)}] as $rules
    | {Rules: ([$rules[] | del(.Owner)]
        + [{RuleArn: arn("listener-rule"; "default"), Priority: "default", Conditions: [],
            Actions: [{Type: "fixed-response", Order: 1, FixedResponseConfig: {StatusCode: "404", ContentType: "text/plain"}}],
            IsDefault: true}]),
       TagDescriptions: [$rules[] | .Owner as $owner | .Actions[].ForwardConfig.TargetGroups[]?
        | {ResourceArn: .TargetGroupArn, Tags: [
            {Key: "ingress.k8s.aws/stack", Value: "k8s-nullplatform-internet-facing"},
            {Key: "ingress.k8s.aws/resource", Value: "nullplatform/\($owner)-svc:8080"}]}]}' > "$TEST_TMP/rules-$listener.json"
  jq '{TagDescriptions: (.TagDescriptions + input.TagDescriptions)}' "$TEST_TMP/tags.json" "$TEST_TMP/rules-$listener.json" > "$TEST_TMP/tags.next" 2>/dev/null \
    || jq '{TagDescriptions}' "$TEST_TMP/rules-$listener.json" > "$TEST_TMP/tags.next"
  mv "$TEST_TMP/tags.next" "$TEST_TMP/tags.json"
  jq 'del(.TagDescriptions)' "$TEST_TMP/rules-$listener.json" > "$TEST_TMP/rules.json"
  mock_on aws "elbv2 describe-rules --listener-arn *$listener *" --stdout-file "$TEST_TMP/rules.json"
}

https_rules() {
  listener_rules 0b4e1d2f6a7c8e91 d "$1"
}

http_rules() {
  mock_reset aws 'elbv2 describe-rules --listener-arn *7a1c3e5b9d2f4a60 *'
  listener_rules 7a1c3e5b9d2f4a60 h "$1"
}

target_group_tags() {
  mock_on aws 'elbv2 describe-tags *' --stdout-file "$TEST_TMP/tags.json"
}

INGRESS="k-8-s-spin-public-$SERVICE_ID-public"
VALIDATING="Validating ALB [k8s-nullplatform-internet-facing] configuration for domain [$DOMAIN]"
CHECKING="Checking domain: $DOMAIN"
NOT_YET='⚠ The ALB does not reflect the expected rules yet'
NOT_RECONCILED='✗ The ingress could not be reconciled'
OTHER_SERVICE='Failed build model due to ingress: nullplatform/k-8-s-spin-public-4f3fc1da-10bf-47e7-8dd8-b9febc3ddea1-public: services \"d-2209183344-301928811\" not found'
INCOMPLETE='ALB validation incomplete, checking Kubernetes events...'
RECONCILED_EVENT='Ingress reported as reconciled, but the ALB does not reflect the expected rules yet'
ALL_RECONCILED='✓ All expected rules are reconciled in ALB'
VALIDATED='✓ ALB configuration validated successfully'
DELETED="Ingress [$INGRESS] does not exist, waiting until no ALB rule has domain [$DOMAIN]"
EVENT_ONLY='ALB reconciliation disabled, will check the ingress reconciliation event only'
DENIED="⚠ Missing elasticloadbalancing:DescribeTags permission: rule ownership cannot be checked; rules on removed paths all count as this ingress's and winners of other ingresses are not detected"
INGRESS_CALL="kubectl get ingress $INGRESS -n nullplatform -o json --ignore-not-found"
LABEL_CALL="kubectl get ingress -n nullplatform -l service_id=$SERVICE_ID -o json"
LB_CALL='aws elbv2 describe-load-balancers --names k8s-nullplatform-internet-facing --region us-east-1 --query LoadBalancers[0].LoadBalancerArn --output text'
EVENTS_CALL="kubectl get events -n nullplatform --field-selector involvedObject.name=$INGRESS,involvedObject.kind=Ingress -o json"

waiting() {
  if [[ "$1" == "[]" ]]; then
    echo "Waiting for ingress [$INGRESS] reconciliation..."
  else
    echo "Waiting for ingress [$INGRESS] reconciliation (paths $1 expected ${2:-present})..."
  fi
}

alb_reads() {
  local listener
  echo "aws elbv2 describe-listeners --load-balancer-arn $ALB_ARN --region us-east-1 --output json"
  for listener in 7a1c3e5b9d2f4a60 0b4e1d2f6a7c8e91; do
    echo "aws elbv2 describe-rules --listener-arn arn:aws:elasticloadbalancing:us-east-1:111122223333:listener/app/k8s-nullplatform-internet-facing/50dc6c495c0c9188/$listener --region us-east-1 --output json"
  done
}

tags_call() {
  local name arns=()
  for name in "$@"; do
    arns+=("arn:aws:elasticloadbalancing:us-east-1:111122223333:targetgroup/k8s-nullplat-$name/0123456789abcdef")
  done
  echo "aws elbv2 describe-tags --resource-arns ${arns[*]} --region us-east-1 --output json"
}

reads_until_second_check() {
  cat <<EOF
$INGRESS_CALL
$LB_CALL
$(alb_reads)
${1:+$1
}$EVENTS_CALL
sleep 10
$(alb_reads)${2:+
$2}
EOF
}

timeout_diagnostics() {
  cat <<EOF
✗ Timeout waiting for ingress reconciliation after 120 seconds

Diagnostic information:
1. Check ALB Ingress Controller logs:
   kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller

2. Check ingress status:
   kubectl describe ingress $INGRESS -n nullplatform

3. Recent events:
EOF
}

@test "refresh passes when only another link is missing from the ALB" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "an ingress found by its service_id label under another name is verified" {
  link_context custom refresh /disputes
  mock_on kubectl "get ingress $INGRESS *" --stdout ""
  jq -c '{items: [.metadata.name = "legacy-exposer"]}' "$FIXTURES/ingress.json" > "$TEST_TMP/labeled.json"
  mock_on kubectl "get ingress -n nullplatform -l service_id=$SERVICE_ID -o json" --stdout-file "$TEST_TMP/labeled.json"
  events
  https_rules '[{"path": "/disputes", "weights": [80, 20], "owner": "legacy-exposer"}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls <<EOF
$INGRESS_CALL
kubectl get ingress -n nullplatform -l service_id=$SERVICE_ID -o json
$LB_CALL
$(alb_reads)
$(tags_call d00 d01)
EOF
}

@test "without an ingress by name or label the link paths cannot be verified" {
  link_context custom refresh /disputes
  mock_on kubectl "get ingress $INGRESS *" --stdout ""
  mock_on kubectl "get ingress -n nullplatform -l service_id=$SERVICE_ID -o json" --stdout '{"items": []}'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
✗ Cannot verify the ALB for ingress [$INGRESS]:
  - /disputes: path is not in the ingress
EOF
  assert_calls <<EOF
$INGRESS_CALL
$LABEL_CALL
EOF
}

@test "refresh times out when the ALB keeps the old weights despite a SuccessfullyReconciled event" {
  link_context custom refresh /disputes
  ingress
  events SuccessfullyReconciled
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo '  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50'
  echo '    - /disputes, /disputes/*: won by 443:1 (this ingress)'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  echo "$RECONCILED_EVENT"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
  [Normal] SuccessfullyReconciled: Successfully reconciled
EOF
}

@test "refresh passes once the ALB applies the new weights" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  https_rules '[{"path": "/disputes", "weights": [20, 80]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50
    - /disputes, /disputes/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls "$(reads_until_second_check "$(tags_call d00 d01)" "$(tags_call d00 d01)")"
}

@test "refresh accepts a target group with weight 0" {
  link_context custom refresh /disputes
  ingress '.metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"] = "{\"type\":\"forward\",\"forwardConfig\":{\"targetGroups\":[{\"serviceName\":\"a\",\"servicePort\":8080,\"weight\":100},{\"serviceName\":\"b\",\"servicePort\":8080,\"weight\":0}]}}"'
  events
  https_rules '[{"path": "/disputes", "weights": [0, 100]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✓ /disputes: weights 0/100
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "refresh passes and warns when another ingress publishes the path with lower precedence" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/disputes", "weights": [80, 20]}, {"path": "/disputes", "weights": [1]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✓ /disputes: weights 20/80
  ⚠ /disputes: also matched by rules 443:2, only the lowest priority per listener and path pattern is checked
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "refresh times out when another ingress wins the path with other weights" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/disputes", "weights": [1], "owner": "other-public"}, {"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo '  ✗ /disputes: weights mismatch: expected=20/80 actual=1'
  echo '    - /disputes, /disputes/*: won by 443:1 (another ingress)'
  echo '  ⚠ /disputes: also matched by rules 443:2, only the lowest priority per listener and path pattern is checked'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
   none
EOF
}

@test "a passing path won by another ingress is warned and still passes" {
  link_context custom refresh /orders
  ingress
  events
  https_rules '[{"path": "/orders", "weights": [1], "owner": "other-public"}, {"path": "/orders", "weights": [1]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/orders"]')
$VALIDATING
$CHECKING
  ✓ /orders: single target group
  ⚠ /orders: won by 443:1 (another ingress) for /orders, /orders/*, traffic for it does not reach this ingress
  ⚠ /orders: also matched by rules 443:2, only the lowest priority per listener and path pattern is checked
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls <<EOF
$INGRESS_CALL
$LB_CALL
$(alb_reads)
$(tags_call d00)
EOF
}

@test "without DescribeTags permission a passing path is not checked for another ingress and still passes" {
  link_context custom refresh /orders
  ingress
  events
  https_rules '[{"path": "/orders", "weights": [1], "owner": "other-public"}]'
  mock_on aws 'elbv2 describe-tags *' --rc 254 \
    --stderr 'An error occurred (AccessDenied) when calling the DescribeTags operation'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/orders"]')
$VALIDATING
$CHECKING
$DENIED
  ✓ /orders: single target group
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "a describe-tags error on a passing path is warned and does not fail the step" {
  link_context custom refresh /orders
  ingress
  events
  https_rules '[{"path": "/orders", "weights": [1], "owner": "other-public"}]'
  mock_on aws 'elbv2 describe-tags *' --rc 254 \
    --stderr 'An error occurred (Throttling) when calling the DescribeTags operation: Rate exceeded'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/orders"]')
$VALIDATING
$CHECKING
⚠ Could not read target group tags, so winners of other ingresses are not detected
  An error occurred (Throttling) when calling the DescribeTags operation: Rate exceeded
  ✓ /orders: single target group
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "refresh passes and warns when another ingress wins the path with matching weights" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/disputes", "weights": [80, 20], "owner": "other-public"}, {"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✓ /disputes: weights 20/80
  ⚠ /disputes: won by 443:1 (another ingress) for /disputes, /disputes/*, traffic for it does not reach this ingress
  ⚠ /disputes: also matched by rules 443:2, only the lowest priority per listener and path pattern is checked
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "refresh passes and warns when the winners' tags cannot be read" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  mock_on aws 'elbv2 describe-tags *' --rc 254 \
    --stderr 'An error occurred (Throttling) when calling the DescribeTags operation: Rate exceeded'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
⚠ Could not read target group tags, so winners of other ingresses are not detected
  An error occurred (Throttling) when calling the DescribeTags operation: Rate exceeded
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "a direct backend waits until the ALB forwards to a single target group" {
  link_context custom refresh /orders
  ingress
  events
  https_rules '[{"path": "/orders", "weights": [80, 20]}]'
  https_rules '[{"path": "/orders", "weights": [1]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/orders"]')
$VALIDATING
$CHECKING
  ✗ /orders: expected 1 target group, found 2
    - /orders, /orders/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /orders: single target group
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls "$(reads_until_second_check "$(tags_call d00 d01)" "$(tags_call d00)")"
}

@test "a response-404 backend is verified as a fixed response" {
  link_context custom refresh /pending
  ingress
  events
  https_rules '[{"path": "/pending", "weights": [1]}]'
  https_rules '[{"path": "/pending", "fixed": "404"}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/pending"]')
$VALIDATING
$CHECKING
  ✗ /pending: expected fixed response 404
    - /pending, /pending/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /pending: fixed response 404
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls "$(reads_until_second_check "$(tags_call d00)")"
}

@test "a redirect that wins on the HTTP listener skips that listener" {
  link_context custom refresh /disputes
  ingress
  events
  http_rules '[{"path": "/disputes", "redirect": true}]'
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "a forward rule that wins over a redirect on the HTTP listener is checked" {
  link_context custom refresh /disputes
  ingress
  events
  http_rules '[{"path": "/disputes", "weights": [1]}, {"path": "/disputes", "redirect": true}]'
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo '  ✗ /disputes: weights mismatch: expected=20/80 actual=1,20/80'
  echo '    - /disputes, /disputes/*: won by 443:1 (this ingress), 80:1 (this ingress)'
  echo '  ⚠ /disputes: also matched by rules 80:2, only the lowest priority per listener and path pattern is checked'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
   none
EOF
}

@test "a rule with extra conditions does not win the path and is warned with its condition" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/disputes", "weights": [1], "header": "http-header"}, {"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✓ /disputes: weights 20/80
  ⚠ /disputes: also matched by rules 443:1 (http-header), only the lowest priority per listener and path pattern is checked
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "each path pattern is checked against its own winning rule" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/disputes", "weights": [1], "patterns": ["/disputes/*"]}, {"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo '  ✗ /disputes: weights mismatch: expected=20/80 actual=1,20/80'
  echo '    - /disputes/*: won by 443:1 (this ingress)'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
   none
EOF
}

@test "a Prefix path waits for a rule on both of its path patterns" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/disputes", "weights": [80, 20], "patterns": ["/disputes"]}]'
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✗ /disputes: missing rule for /disputes/*
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "/api is not found when the ALB only has /api-v2" {
  link_context custom refresh /api
  ingress '.spec.rules[0].http.paths += [{"path": "/api", "pathType": "Prefix", "backend": {"service": {"name": "d-1804970690-1", "port": {"number": 8080}}}}]'
  events
  https_rules '[{"path": "/api-v2", "weights": [1]}]'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/api"]')
$VALIDATING
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo '  ✗ /api: missing rule'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
   none
EOF
}

@test "refresh fails when its path is not in the ingress" {
  link_context custom refresh /missing
  ingress
  events

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/missing"]')
$VALIDATING
✗ Cannot verify the ALB for ingress [$INGRESS]:
  - /missing: path is not in the ingress
EOF
  assert_calls "$INGRESS_CALL"
}

@test "unlink passes once the path is gone from the ALB" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  events
  https_rules '[{"path": "/orders", "weights": [1]}, {"path": "/disputes", "weights": [80, 20]}]'
  https_rules '[{"path": "/orders", "weights": [1]}]'

  target_group_tags

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$CHECKING
  ✗ /disputes: still present in ALB
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: removed from ALB
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls "$(reads_until_second_check "$(tags_call d10 d11)")"
}

@test "unlink times out while the path stays in the ALB" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  events SuccessfullyReconciled
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'

  target_group_tags

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo '  ✗ /disputes: still present in ALB'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  echo "$RECONCILED_EVENT"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
  [Normal] SuccessfullyReconciled: Successfully reconciled
EOF
}

@test "time spent in slow API calls counts toward the wait" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  events SuccessfullyReconciled
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags
  echo 1792576800 > "$TEST_TMP/clock"
  mkdir -p "$TEST_TMP/bin"
  cat > "$TEST_TMP/bin/date" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == "-u +%s" ]]; then
  now=$(<"$TEST_TMP/clock")
  echo $((now + 15)) > "$TEST_TMP/clock"
  echo "$now"
  exit 0
fi
exec /bin/date "$@"
SH
  chmod +x "$TEST_TMP/bin/date"

  PATH="$TEST_TMP/bin:$PATH" RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$(for s in 0 15 30 45 60 75 90 105; do
  echo "$CHECKING"
  echo '  ✗ /disputes: still present in ALB'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  echo "$RECONCILED_EVENT"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
  [Normal] SuccessfullyReconciled: Successfully reconciled
EOF
}

@test "an unreadable clock falls back to counting the sleeps" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  events SuccessfullyReconciled
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  target_group_tags
  mkdir -p "$TEST_TMP/bin"
  cat > "$TEST_TMP/bin/date" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == "-u +%s" ]]; then
  exit 1
fi
exec /bin/date "$@"
SH
  chmod +x "$TEST_TMP/bin/date"

  PATH="$TEST_TMP/bin:$PATH" RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo '  ✗ /disputes: still present in ALB'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  echo "$RECONCILED_EVENT"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
  [Normal] SuccessfullyReconciled: Successfully reconciled
EOF
}

@test "unlink of the last path waits for / to answer 404" {
  link_context delete delete /disputes
  ingress '.spec.rules[0].http.paths = [{"path": "/", "pathType": "Prefix", "backend": {"service": {"name": "response-404", "port": {"name": "use-annotation"}}}}]'
  events
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  https_rules '[{"path": "/", "fixed": "404"}]'

  target_group_tags

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$CHECKING
  ✗ /disputes: still present in ALB
  ✗ /: missing rule
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: removed from ALB
  ✓ /: fixed response 404
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls "$(reads_until_second_check "$(tags_call d00 d01)")"
}

@test "unlink waits only for its own rules and warns about another ingress on the path" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  events
  https_rules '[{"path": "/disputes", "weights": [1], "owner": "other-public"}, {"path": "/disputes", "weights": [80, 20]}]'
  https_rules '[{"path": "/disputes", "weights": [1], "owner": "other-public"}]'
  target_group_tags

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$CHECKING
  ✗ /disputes: still present in ALB
  ⚠ /disputes: also matched by rules 443:1 of other ingresses, only this ingress's rules must be removed
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: removed from ALB
  ⚠ /disputes: also matched by rules 443:1 of other ingresses, only this ingress's rules must be removed
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls <<EOF
$(reads_until_second_check "$(tags_call d00 d10 d11)")
$(tags_call d00)
EOF
}

@test "unlink reads target group tags in batches of 20" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  events
  https_rules "$(jq -nc '[{path: "/disputes", weights: [range(21) | 1], owner: "other-public"}]')"
  target_group_tags

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$CHECKING
  ✓ /disputes: removed from ALB
  ⚠ /disputes: also matched by rules 443:1 of other ingresses, only this ingress's rules must be removed
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_same 'target groups per describe-tags call' $'20\n1' \
    "$(calls_of aws | sed -n 's/^elbv2 describe-tags --resource-arns \(.*\) --region .*/\1/p' | awk '{print NF}')"
}

@test "a describe-tags error other than AccessDenied fails the unlink without waiting" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  events
  https_rules '[{"path": "/disputes", "weights": [1]}]'
  mock_on aws 'elbv2 describe-tags *' --rc 254 \
    --stderr 'An error occurred (Throttling) when calling the DescribeTags operation: Rate exceeded'

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$CHECKING
✗ Could not read target group tags to identify the rules of ingress [$INGRESS]
  An error occurred (Throttling) when calling the DescribeTags operation: Rate exceeded
EOF
  assert_calls <<EOF
$INGRESS_CALL
$LB_CALL
$(alb_reads)
$(tags_call d00)
EOF
}

@test "without DescribeTags permission unlink waits until no rule matches the path and warns once" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  events
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  https_rules '[{"path": "/orders", "weights": [1]}]'
  mock_on aws 'elbv2 describe-tags *' --rc 254 \
    --stderr 'An error occurred (AccessDenied) when calling the DescribeTags operation: User: arn:aws:sts::111122223333:assumed-role/agent/x is not authorized to perform: elasticloadbalancing:DescribeTags'

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$CHECKING
$DENIED
  ✗ /disputes: still present in ALB
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✗ /disputes: still present in ALB
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (10s/120s)
$CHECKING
  ✓ /disputes: removed from ALB
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "without DescribeTags permission unlink times out while another ingress keeps the path" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  events
  https_rules '[{"path": "/disputes", "weights": [1], "owner": "other-public"}]'
  mock_on aws 'elbv2 describe-tags *' --rc 254 \
    --stderr 'An error occurred (AccessDeniedException) when calling the DescribeTags operation'

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  [[ "$s" != 0 ]] || echo "$DENIED"
  echo '  ✗ /disputes: still present in ALB'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
   none
EOF
}

@test "without DescribeTags permission a failing winner is reported with an unknown ingress" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/disputes", "weights": [1], "owner": "other-public"}, {"path": "/disputes", "weights": [80, 20]}]'
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  mock_on aws 'elbv2 describe-tags *' --rc 254 \
    --stderr 'User: arn:aws:sts::111122223333:assumed-role/agent/x is not authorized to perform: elasticloadbalancing:DescribeTags'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
$DENIED
  ✗ /disputes: weights mismatch: expected=20/80 actual=1
    - /disputes, /disputes/*: won by 443:1 (ingress unknown, no DescribeTags permission)
  ⚠ /disputes: also matched by rules 443:2, only the lowest priority per listener and path pattern is checked
$NOT_YET
$INCOMPLETE
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "unlink of the last path passes when the 404 wins over another ingress on /" {
  link_context delete delete /disputes
  ingress '.spec.rules[0].http.paths = [{"path": "/", "pathType": "Prefix", "backend": {"service": {"name": "response-404", "port": {"name": "use-annotation"}}}}]'
  events
  https_rules '[{"path": "/", "fixed": "404"}, {"path": "/", "weights": [1], "owner": "other-public"}]'

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$CHECKING
  ✓ /disputes: removed from ALB
  ✓ /: fixed response 404
  ⚠ /: also matched by rules 443:2, only the lowest priority per listener and path pattern is checked
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "unlink fails when the path is still in the ingress" {
  link_context delete delete /disputes
  ingress
  events

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
✗ Cannot verify the ALB for ingress [$INGRESS]:
  - /disputes: path is still in the ingress
EOF
}

@test "unlink workflow verifies the removal after apply" {
  run yq -r '.steps[] | select(.name == "apply") | [.post.file, .post.configuration.RECONCILIATION_EXPECTATION] | join(" ")' \
    "$REPO_ROOT/workflows/unlink.yaml"

  assert_output '$SERVICE_PATH/scripts/verify_or_reapply absent'
}

@test "service creation with ALB checks the domain rule" {
  service_creation_context
  ingress '.spec.rules[0].http.paths = [{"path": "/", "pathType": "Prefix", "backend": {"service": {"name": "response-404", "port": {"name": "use-annotation"}}}}] | .metadata.annotations |= del(.["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"])'
  events
  https_rules '[{"path": "/", "fixed": "404"}]'

  IS_SERVICE_CREATION=true run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '[]')
$VALIDATING
$CHECKING
✓ Domain rule is configured in ALB
$VALIDATED
NEXT
EOF
}

@test "service creation without ALB passes on the reconciliation event" {
  service_creation_context
  ingress
  events SuccessfullyReconciled

  ALB_RECONCILIATION_ENABLED=false IS_SERVICE_CREATION=true run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '[]')
$EVENT_ONLY
✓ Ingress was successfully reconciled (via event)
NEXT
EOF
  assert_calls <<EOF
$INGRESS_CALL
$EVENTS_CALL
EOF
}

@test "service creation without ALB times out without an event" {
  service_creation_context
  ingress
  events

  ALB_RECONCILIATION_ENABLED=false IS_SERVICE_CREATION=true run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '[]')
$EVENT_ONLY
$(for s in $(seq 0 10 110); do echo "Waiting for the ingress reconciliation event... (${s}s/120s)"; done)
$(timeout_diagnostics)
   none
EOF
}

@test "service delete waits until no ALB rule has the domain" {
  service_delete_context
  mock_on kubectl 'get ingress *' --stdout ''
  https_rules '[{"path": "/", "fixed": "404"}]'
  https_rules '[]'

  run_step "$STEP" "$BUILD_CONTEXT" "$CREATE_POST"

  assert_next
  assert_output <<EOF
$(waiting '[]')
$VALIDATING
$DELETED
$CHECKING
  ✗ Domain still in ALB rules: $DOMAIN
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
✓ No rules for the domain are left in ALB
$VALIDATED
NEXT
EOF
  assert_calls <<EOF
$INGRESS_CALL
$LABEL_CALL
$LB_CALL
$(alb_reads)
sleep 10
$(alb_reads)
EOF
}

@test "service delete waits only for its own rules and warns about another ingress on the domain" {
  service_delete_context
  mock_on kubectl 'get ingress *' --stdout ''
  https_rules '[{"path": "/other", "weights": [1], "owner": "other-public"}, {"path": "/", "weights": [1]}]'
  https_rules '[{"path": "/other", "weights": [1], "owner": "other-public"}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT" "$CREATE_POST"

  assert_next
  assert_output <<EOF
$(waiting '[]')
$VALIDATING
$DELETED
$CHECKING
  ⚠ Domain also matched by rules 443:1 of other ingresses, only this ingress's rules must be removed
  ✗ Domain still in ALB rules: $DOMAIN
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ⚠ Domain also matched by rules 443:1 of other ingresses, only this ingress's rules must be removed
✓ No rules for the domain are left in ALB
$VALIDATED
NEXT
EOF
  assert_calls <<EOF
$INGRESS_CALL
$LABEL_CALL
$LB_CALL
$(alb_reads)
$(tags_call d00 d10)
sleep 10
$(alb_reads)
$(tags_call d00)
EOF
}

@test "service delete without DescribeTags permission waits for every rule on the domain" {
  service_delete_context
  mock_on kubectl 'get ingress *' --stdout ''
  https_rules '[{"path": "/other", "weights": [1], "owner": "other-public"}, {"path": "/", "weights": [1]}]'
  https_rules '[{"path": "/other", "weights": [1], "owner": "other-public"}]'
  https_rules '[]'
  mock_on aws 'elbv2 describe-tags *' --rc 254 \
    --stderr 'An error occurred (AccessDenied) when calling the DescribeTags operation'

  run_step "$STEP" "$BUILD_CONTEXT" "$CREATE_POST"

  assert_next
  assert_output <<EOF
$(waiting '[]')
$VALIDATING
$DELETED
$CHECKING
$DENIED
  ✗ Domain still in ALB rules: $DOMAIN
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✗ Domain still in ALB rules: $DOMAIN
Waiting for ALB reconciliation... (10s/120s)
$CHECKING
✓ No rules for the domain are left in ALB
$VALIDATED
NEXT
EOF
}

@test "service delete times out while a rule of this ingress keeps the domain" {
  service_delete_context
  mock_on kubectl 'get ingress *' --stdout ''
  https_rules '[{"path": "/", "weights": [1]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT" "$CREATE_POST"

  assert_no_next
  assert_output <<EOF
$(waiting '[]')
$VALIDATING
$DELETED
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo "  ✗ Domain still in ALB rules: $DOMAIN"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
✗ Timeout waiting for the ALB to drop the rules of domain [$DOMAIN] after 120 seconds
Check the ALB Ingress Controller logs: kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
EOF
}

@test "service delete warns and passes when only rules of unknown owner keep the domain at the timeout" {
  service_delete_context
  mock_on kubectl 'get ingress *' --stdout ''
  https_rules '[{"path": "/", "fixed": "404"}]'

  run_step "$STEP" "$BUILD_CONTEXT" "$CREATE_POST"

  assert_next
  assert_output <<EOF
$(waiting '[]')
$VALIDATING
$DELETED
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo "  ✗ Domain still in ALB rules: $DOMAIN"
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
⚠ Rules 443:1 still match domain [$DOMAIN] after 120 seconds, but their owner cannot be told (fixed response or no DescribeTags), so they may belong to another ingress; check them in the ALB
NEXT
EOF
}

@test "service delete without DescribeTags warns and passes when a rule keeps the domain at the timeout" {
  service_delete_context
  mock_on kubectl 'get ingress *' --stdout ''
  https_rules '[{"path": "/other", "weights": [1], "owner": "other-public"}]'
  mock_on aws 'elbv2 describe-tags *' --rc 254 \
    --stderr 'An error occurred (AccessDenied) when calling the DescribeTags operation'

  MAX_WAIT_SECONDS=10 run_step "$STEP" "$BUILD_CONTEXT" "$CREATE_POST"

  assert_next
  assert_output <<EOF
$(waiting '[]')
$VALIDATING
$DELETED
$CHECKING
$DENIED
  ✗ Domain still in ALB rules: $DOMAIN
Waiting for ALB reconciliation... (0s/10s)
⚠ Rules 443:1 still match domain [$DOMAIN] after 10 seconds, but their owner cannot be told (fixed response or no DescribeTags), so they may belong to another ingress; check them in the ALB
NEXT
EOF
}

@test "service delete passes when the ALB itself is gone" {
  service_delete_context
  mock_on kubectl 'get ingress *' --stdout ''
  mock_reset aws 'elbv2 describe-load-balancers*'
  mock_on aws 'elbv2 describe-load-balancers*' --rc 254 \
    --stderr 'An error occurred (LoadBalancerNotFound) when calling the DescribeLoadBalancers operation: One or more load balancers not found'

  run_step "$STEP" "$BUILD_CONTEXT" "$CREATE_POST"

  assert_next
  assert_output <<EOF
$(waiting '[]')
$VALIDATING
✓ ALB [k8s-nullplatform-internet-facing] no longer exists, so no rule for domain [$DOMAIN] is left
NEXT
EOF
  assert_calls <<EOF
$INGRESS_CALL
$LABEL_CALL
$LB_CALL
EOF
}

@test "a missing ALB still fails while the ingress exists" {
  link_context custom refresh /disputes
  ingress
  mock_reset aws 'elbv2 describe-load-balancers*'
  mock_on aws 'elbv2 describe-load-balancers*' --rc 254 \
    --stderr 'An error occurred (LoadBalancerNotFound) when calling the DescribeLoadBalancers operation: One or more load balancers not found'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
✗ Could not describe ALB [k8s-nullplatform-internet-facing] in region [us-east-1]
  An error occurred (LoadBalancerNotFound) when calling the DescribeLoadBalancers operation: One or more load balancers not found
EOF
}

@test "service delete without ALB passes once the ingress is gone" {
  service_delete_context
  mock_on kubectl 'get ingress *' --stdout ''

  ALB_RECONCILIATION_ENABLED=false run_step "$STEP" "$BUILD_CONTEXT" "$CREATE_POST"

  assert_next
  assert_output <<EOF
$(waiting '[]')
$EVENT_ONLY
✓ Ingress [$INGRESS] does not exist, nothing to reconcile
NEXT
EOF
  assert_calls "$INGRESS_CALL
$LABEL_CALL"
}

@test "refresh without ALB logs that its paths are not verified" {
  link_context custom refresh /disputes

  ALB_RECONCILIATION_ENABLED=false run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
⚠ Skipping verification: ALB_RECONCILIATION_ENABLED is not true, so nothing is verified for paths ["/disputes"]. The controller aggregates its reconciliation event instead of emitting a new one, so only the ALB can confirm a rule update.
NEXT
EOF
  assert_calls ''
}

@test "a describe-rules error fails the step without waiting" {
  link_context custom refresh /disputes
  ingress
  events
  mock_on aws 'elbv2 describe-rules --listener-arn *0b4e1d2f6a7c8e91 *' --rc 254 \
    --stderr 'An error occurred (AccessDenied) when calling the DescribeRules operation'

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
✗ Could not get rules for listener [arn:aws:elasticloadbalancing:us-east-1:111122223333:listener/app/k8s-nullplatform-internet-facing/50dc6c495c0c9188/0b4e1d2f6a7c8e91]
  An error occurred (AccessDenied) when calling the DescribeRules operation
EOF
  assert_calls <<EOF
$INGRESS_CALL
$LB_CALL
$(alb_reads)
EOF
}

@test "an invalid RECONCILIATION_EXPECTATION fails before reading anything" {
  link_context custom refresh /disputes

  ALB_RECONCILIATION_ENABLED=false RECONCILIATION_EXPECTATION=gone run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output '✗ Invalid RECONCILIATION_EXPECTATION [gone]: expected present or absent'
  assert_calls ''
}

@test "VERIFY_PATHS overrides the link paths" {
  link_context custom refresh /disputes
  ingress
  events
  https_rules '[{"path": "/orders", "weights": [1]}, {"path": "/payments", "weights": [1]}]'
  target_group_tags

  VERIFY_PATHS='["/orders", "/payments"]' run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/orders", "/payments"]')
$VALIDATING
$CHECKING
  ✓ /orders: single target group
  ✓ /payments: single target group
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "VERIFY_SCOPE=all verifies every path of the live ingress instead of the link paths" {
  link_context custom refresh /disputes
  ingress '.spec.rules[0].http.paths |= map(select(.path == "/orders" or .path == "/payments"))'
  events
  https_rules '[{"path": "/orders", "weights": [1]}, {"path": "/payments", "weights": [1]}]'
  target_group_tags

  VERIFY_SCOPE=all run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/orders","/payments"]')
$VALIDATING
$CHECKING
  ✓ /orders: single target group
  ✓ /payments: single target group
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls <<EOF
$INGRESS_CALL
$LB_CALL
$(alb_reads)
$(tags_call d00 d10)
EOF
}

@test "an invalid VERIFY_SCOPE fails without reading anything" {
  link_context custom refresh /disputes

  VERIFY_SCOPE=everything run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output '✗ Invalid VERIFY_SCOPE [everything]: expected link or all'
  assert_calls ''
}

@test "link creation without ALB keeps checking only the reconciliation event" {
  link_context create create /missing
  CONTEXT=$(jq -c '.parameters.path = "/missing"' <<<"$CONTEXT")
  ingress
  events SuccessfullyReconciled

  ALB_RECONCILIATION_ENABLED=false run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/missing"]')
ALB reconciliation disabled, will check the ingress reconciliation event only: paths ["/missing"] are not verified in the ALB
✓ Ingress was successfully reconciled (via event)
NEXT
EOF
  assert_calls <<EOF
$INGRESS_CALL
$EVENTS_CALL
EOF
}

@test "a failure event for another link's service is logged and the ALB keeps being polled" {
  link_context custom refresh /disputes
  ingress
  failure_events "[{\"message\": \"$OTHER_SERVICE\"}]"
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  https_rules '[{"path": "/disputes", "weights": [20, 80]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50
    - /disputes, /disputes/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
Failure events not attributable to paths ["/disputes"], still waiting for the ALB:
  - [FailedBuildModel] Failed build model due to ingress: nullplatform/$INGRESS: services "d-2209183344-301928811" not found
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
  assert_calls "$(reads_until_second_check "$(tags_call d00 d01)" "$(tags_call d00 d01)")"
}

@test "a failure event for another link's service is logged once and the step times out" {
  link_context custom refresh /disputes
  ingress
  failure_events "[{\"message\": \"$OTHER_SERVICE\"}]"
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$(for s in $(seq 0 10 110); do
  echo "$CHECKING"
  echo '  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50'
  echo '    - /disputes, /disputes/*: won by 443:1 (this ingress)'
  echo "$NOT_YET"
  echo "$INCOMPLETE"
  if [ "$s" -eq 0 ]; then
    echo 'Failure events not attributable to paths ["/disputes"], still waiting for the ALB:'
    echo "  - [FailedBuildModel] Failed build model due to ingress: nullplatform/$INGRESS: services \"d-2209183344-301928811\" not found"
  fi
  echo "Waiting for ALB reconciliation... (${s}s/120s)"
done)
$(timeout_diagnostics)
  [Warning] FailedBuildModel: Failed build model due to ingress: nullplatform/$INGRESS: services "d-2209183344-301928811" not found
EOF
}

@test "a failure event for a service of the link fails at once" {
  link_context custom refresh /disputes
  ingress
  failure_events '[{"message": "Failed build model due to services \"d-1804970690-217383430\" not found"}]'
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50
    - /disputes, /disputes/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
$NOT_RECONCILED
  - [FailedBuildModel] Failed build model due to services "d-1804970690-217383430" not found
EOF
  assert_calls <<EOF
$INGRESS_CALL
$LB_CALL
$(alb_reads)
$(tags_call d00 d01)
$EVENTS_CALL
EOF
}

@test "a failure event for the bg-deployment action of the link fails at once" {
  link_context custom refresh /disputes
  ingress
  failure_events '[{"message": "Failed build model due to annotation alb.ingress.kubernetes.io/actions.bg-deployment-1804970690: invalid forwardConfig"}]'
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50
    - /disputes, /disputes/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
$NOT_RECONCILED
  - [FailedBuildModel] Failed build model due to annotation alb.ingress.kubernetes.io/actions.bg-deployment-1804970690: invalid forwardConfig
EOF
}

@test "names that only contain the scope id or a name of the link are not attributed to it" {
  link_context custom refresh /disputes
  ingress
  failure_events '[
    {"message": "services \"d-91804970690-217383430\" not found"},
    {"message": "services \"d-1804970690-2173834301\" not found"},
    {"message": "annotation alb.ingress.kubernetes.io/actions.bg-deployment-18049706901 is invalid"}
  ]'
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  https_rules '[{"path": "/disputes", "weights": [20, 80]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50
    - /disputes, /disputes/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
Failure events not attributable to paths ["/disputes"], still waiting for the ALB:
  - [FailedBuildModel] services "d-91804970690-217383430" not found
  - [FailedBuildModel] services "d-1804970690-2173834301" not found
  - [FailedBuildModel] annotation alb.ingress.kubernetes.io/actions.bg-deployment-18049706901 is invalid
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "a certificate failure event fails at once with the diagnostic" {
  link_context custom refresh /disputes
  ingress
  failure_events "[{\"message\": \"Failed build model due to no certificate found for host: $DOMAIN\"}]"
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50
    - /disputes, /disputes/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
$NOT_RECONCILED
  - [FailedBuildModel] Failed build model due to no certificate found for host: $DOMAIN
Root cause: The ingress hostname does not match any available SSL/TLS certificate
To fix this issue:
  1. Verify the hostname in your ingress matches a certificate in ACM (AWS Certificate Manager)
  2. Check the 'alb.ingress.kubernetes.io/certificate-arn' annotation points to a valid certificate
  3. Ensure the certificate includes the exact hostname or a wildcard that covers it
EOF
}

@test "a certificate failure of another exposer's host is logged and the ALB keeps being polled" {
  link_context custom refresh /disputes
  ingress
  failure_events '[
    {"message": "Failed build model due to ingress: nullplatform/k-8-s-other-public: no certificate found for host: other.example.com"},
    {"message": "Failed build model due to ingress: nullplatform/k-8-s-other-public: no certificate found for host: api.dev.spin.example.com.mx"}
  ]'
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  https_rules '[{"path": "/disputes", "weights": [20, 80]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50
    - /disputes, /disputes/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
Failure events not attributable to paths ["/disputes"], still waiting for the ALB:
  - [FailedBuildModel] Failed build model due to ingress: nullplatform/k-8-s-other-public: no certificate found for host: other.example.com
  - [FailedBuildModel] Failed build model due to ingress: nullplatform/k-8-s-other-public: no certificate found for host: api.dev.spin.example.com.mx
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: weights 20/80
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "a certificate failure naming this ingress fails at once" {
  link_context custom refresh /disputes
  ingress
  failure_events "[{\"message\": \"Failed build model due to ingress: nullplatform/$INGRESS: no certificate found for host: *.spin.example.com\"}]"
  https_rules '[{"path": "/disputes", "weights": [50, 50]}]'
  target_group_tags

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
$CHECKING
  ✗ /disputes: weights mismatch: expected=20/80 actual=50/50
    - /disputes, /disputes/*: won by 443:1 (this ingress)
$NOT_YET
$INCOMPLETE
$NOT_RECONCILED
  - [FailedBuildModel] Failed build model due to ingress: nullplatform/$INGRESS: no certificate found for host: *.spin.example.com
Root cause: The ingress hostname does not match any available SSL/TLS certificate
To fix this issue:
  1. Verify the hostname in your ingress matches a certificate in ACM (AWS Certificate Manager)
  2. Check the 'alb.ingress.kubernetes.io/certificate-arn' annotation points to a valid certificate
  3. Ensure the certificate includes the exact hostname or a wildcard that covers it
EOF
}

@test "VERIFY_SCOPE=all attributes the services of every path of the ingress" {
  link_context custom refresh /disputes
  ingress '.spec.rules[0].http.paths |= map(select(.path == "/orders" or .path == "/payments"))'
  failure_events "[
    {\"message\": \"services \\\"d-1804970690-217383430\\\" not found\"},
    {\"message\": \"$OTHER_SERVICE\"}
  ]"
  https_rules '[{"path": "/orders", "weights": [80, 20]}, {"path": "/payments", "weights": [1]}]'
  target_group_tags

  VERIFY_SCOPE=all run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/orders","/payments"]')
$VALIDATING
$CHECKING
  ✗ /orders: expected 1 target group, found 2
    - /orders, /orders/*: won by 443:1 (this ingress)
  ✓ /payments: single target group
$NOT_YET
$INCOMPLETE
Failure events not attributable to paths ["/orders","/payments"], still waiting for the ALB:
  - [FailedBuildModel] services "d-1804970690-217383430" not found
$NOT_RECONCILED
  - [FailedBuildModel] Failed build model due to ingress: nullplatform/$INGRESS: services "d-2209183344-301928811" not found
EOF
}

@test "unlink logs failure events and waits for the path to leave the ALB" {
  link_context delete delete /disputes
  ingress 'del(.spec.rules[0].http.paths[] | select(.path == "/disputes"))'
  failure_events '[{"message": "services \"d-1804970690-217383430\" not found"}]'
  https_rules '[{"path": "/disputes", "weights": [80, 20]}]'
  https_rules '[{"path": "/orders", "weights": [1]}]'
  target_group_tags

  RECONCILIATION_EXPECTATION=absent run_step "$STEP" "$BUILD_CONTEXT"

  assert_next
  assert_output <<EOF
$(waiting '["/disputes"]' absent)
$VALIDATING
$CHECKING
  ✗ /disputes: still present in ALB
$NOT_YET
$INCOMPLETE
Failure events not attributable to paths ["/disputes"], still waiting for the ALB:
  - [FailedBuildModel] services "d-1804970690-217383430" not found
Waiting for ALB reconciliation... (0s/120s)
$CHECKING
  ✓ /disputes: removed from ALB
$ALL_RECONCILED
$VALIDATED
NEXT
EOF
}

@test "service creation without ALB fails on any failure event" {
  service_creation_context
  ingress
  failure_events "[{\"message\": \"$OTHER_SERVICE\"}]"

  ALB_RECONCILIATION_ENABLED=false IS_SERVICE_CREATION=true run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '[]')
$EVENT_ONLY
$NOT_RECONCILED
  - [FailedBuildModel] Failed build model due to ingress: nullplatform/$INGRESS: services "d-2209183344-301928811" not found
EOF
}

@test "a verified path the extractor cannot read fails before reading the ALB" {
  link_context custom refresh /disputes
  ingress '.metadata.annotations["alb.ingress.kubernetes.io/actions.bg-deployment-1804970690"] = "{\"type\":\"authenticate-oidc\"}"'
  events

  run_step "$STEP" "$BUILD_CONTEXT"

  assert_no_next
  assert_output <<EOF
$(waiting '["/disputes"]')
$VALIDATING
✗ Could not read the services referenced by paths ["/disputes"] in ingress [$INGRESS]: ingress $INGRESS: annotation alb.ingress.kubernetes.io/actions.bg-deployment-1804970690 has unsupported action type authenticate-oidc
EOF
  assert_calls "$INGRESS_CALL"
}
