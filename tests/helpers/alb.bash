#!/usr/bin/env bash

ALB_FIXTURES="$REPO_ROOT/tests/scope_exposer/fixtures/verify_ingress_reconciliation"
ALB_ARN="arn:aws:elasticloadbalancing:us-east-1:111122223333:loadbalancer/app/k8s-nullplatform-internet-facing/50dc6c495c0c9188"
ALB_LISTENER_PREFIX="arn:aws:elasticloadbalancing:us-east-1:111122223333:listener/app/k8s-nullplatform-internet-facing/50dc6c495c0c9188"

alb_setup() {
  export ALB_NAME="k8s-nullplatform-internet-facing"
  export AWS_REGION="us-east-1"
  mock_on aws 'elbv2 describe-load-balancers*' --stdout "$ALB_ARN"
  mock_on aws 'elbv2 describe-listeners*' --stdout-file "$ALB_FIXTURES/describe-listeners.json"
  mock_on aws 'elbv2 describe-rules --listener-arn *7a1c3e5b9d2f4a60 *' --stdout-file "$ALB_FIXTURES/describe-rules-http.json"
}

https_rules() {
  local domain="$1" specs="$2"
  jq -n --arg domain "$domain" --argjson specs "$specs" '
    def arn($id): "arn:aws:elasticloadbalancing:us-east-1:111122223333:listener-rule/app/k8s-nullplatform-internet-facing/50dc6c495c0c9188/0b4e1d2f6a7c8e91/\($id)";
    def action($i):
      if .fixed then {Type: "fixed-response", Order: 1, FixedResponseConfig: {StatusCode: .fixed, ContentType: "text/plain"}}
      else {Type: "forward", Order: 1, ForwardConfig: {TargetGroups: [.weights | to_entries[] | {TargetGroupArn: "arn:aws:elasticloadbalancing:us-east-1:111122223333:targetgroup/k8s-nullplat-d\($i)\(.key)/0123456789abcdef", Weight: .value}]}}
      end;
    {Rules: [$specs | to_entries[] | .key as $i | .value
      | (if .path == "/" then ["/*"] else [.path, .path + "/*"] end) as $patterns
      | {RuleArn: arn("rule\($i)"), Priority: "\($i + 1)",
         Conditions: [
           {Field: "host-header", Values: [$domain]},
           {Field: "path-pattern", Values: $patterns}
         ],
         Actions: [action($i)], IsDefault: false}]}' > "$TEST_TMP/rules-https.json"
  mock_on aws 'elbv2 describe-rules --listener-arn *0b4e1d2f6a7c8e91 *' --stdout-file "$TEST_TMP/rules-https.json"
  jq --arg owner "${K8S_NAMESPACE:-nullplatform}/${INGRESS:-ingress}" '{TagDescriptions: [.Rules[].Actions[].ForwardConfig.TargetGroups[]?
    | {ResourceArn: .TargetGroupArn, Tags: [{Key: "ingress.k8s.aws/resource", Value: "\($owner)-svc:8080"}]}]}' "$TEST_TMP/rules-https.json" > "$TEST_TMP/tags-https.next"
  if [[ -f "$TEST_TMP/tags-https.json" ]]; then
    jq -s '{TagDescriptions: (map(.TagDescriptions[]) | unique_by(.ResourceArn))}' "$TEST_TMP/tags-https.json" "$TEST_TMP/tags-https.next" > "$TEST_TMP/tags-https.merged"
    mv "$TEST_TMP/tags-https.merged" "$TEST_TMP/tags-https.next"
  fi
  mv "$TEST_TMP/tags-https.next" "$TEST_TMP/tags-https.json"
  mock_reset aws 'elbv2 describe-tags *'
  mock_on aws 'elbv2 describe-tags *' --stdout-file "$TEST_TMP/tags-https.json"
}

alb_calls() {
  local listener
  echo "aws elbv2 describe-load-balancers --names $ALB_NAME --region $AWS_REGION --query LoadBalancers[0].LoadBalancerArn --output text"
  echo "aws elbv2 describe-listeners --load-balancer-arn $ALB_ARN --region $AWS_REGION --output json"
  for listener in 7a1c3e5b9d2f4a60 0b4e1d2f6a7c8e91; do
    echo "aws elbv2 describe-rules --listener-arn $ALB_LISTENER_PREFIX/$listener --region $AWS_REGION --output json"
  done
}

alb_tags_call() {
  local name arns=()
  for name in "$@"; do
    arns+=("arn:aws:elasticloadbalancing:us-east-1:111122223333:targetgroup/k8s-nullplat-$name/0123456789abcdef")
  done
  echo "aws elbv2 describe-tags --resource-arns ${arns[*]} --region $AWS_REGION --output json"
}
