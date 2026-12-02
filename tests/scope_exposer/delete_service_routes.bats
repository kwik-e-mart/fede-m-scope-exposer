#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

setup() {
  setup_common
  SCRIPT="$REPO_ROOT/scripts/delete_service_routes"
  export CONTEXT='{"service":{"id":"svc-1"}}'
}

@test "deletes the routes left with the service id" {
  mock_on kubectl 'delete httproute *'

  run_step "$SCRIPT"

  assert_next
  assert_calls 'kubectl delete httproute -A -l service_id=svc-1 --ignore-not-found'
}

@test "a failed delete fails" {
  mock_on kubectl 'delete httproute *' --rc 1 --stderr 'Forbidden'

  run_step "$SCRIPT"

  assert_no_next
}

@test "a context without service id deletes nothing" {
  export CONTEXT='{"service":{}}'

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: the action context has no service id'
  assert_calls ''
}
