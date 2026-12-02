#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load 'common'

setup() {
  setup_common
}

@test "mock_on queues responses for the same pattern and repeats the last one" {
  mock_on np 'link read --id 1*' --stdout '{"status":"updating"}'
  mock_on np 'link read --id 1*' --stdout '{"status":"active"}'

  [[ "$(np link read --id 1 --format json)" == '{"status":"updating"}' ]] || false
  [[ "$(np link read --id 1 --format json)" == '{"status":"active"}' ]] || false
  [[ "$(np link read --id 1 --format json)" == '{"status":"active"}' ]]
}

@test "mock_on models rc, stderr and stdout files" {
  printf '{"results":[]}\n' > "$TEST_TMP/page.json"
  mock_on np 'link list*' --stdout-file "$TEST_TMP/page.json"
  mock_on kubectl 'get ingress*' --rc 1 --stderr 'forbidden'

  [[ "$(np link list --nrn x)" == '{"results":[]}' ]] || false
  run kubectl get ingress -n ns
  [[ "$status" -eq 1 ]] || false
  [[ "$output" == 'forbidden' ]]
}

@test "unmatched calls exit 127 with a clear message, sleep does not" {
  run -127 aws sts get-caller-identity
  [[ "$output" == 'mock aws: no response registered for: sts get-caller-identity' ]] || false
  run sleep 300
  [[ "$status" -eq 0 ]] || false
  [[ "$output" == '' ]]
}

@test "calls_of lists the recorded arguments per command" {
  mock_on np 'link read*'
  mock_on kubectl 'get pods'
  sleep 5
  np link read --id 7
  kubectl get pods

  [[ "$(calls_of np)" == 'link read --id 7' ]] || false
  [[ "$(calls_of sleep)" == '5' ]] || false
  [[ "$(calls_of kubectl)" == 'get pods' ]]
}

@test "run_step sources previous steps and reports whether the next step runs" {
  printf 'export FOO=bar\n' > "$TEST_TMP/previous"
  printf '[[ "$FOO" == bar ]] || exit 1\nreturn 0\n' > "$TEST_TMP/ok"
  printf 'exit 1\n' > "$TEST_TMP/fails"

  run_step "$TEST_TMP/ok" "$TEST_TMP/previous"
  assert_next
  run_step "$TEST_TMP/fails"
  assert_no_next
}

@test "assert_output and assert_calls compare the whole text and print a diff" {
  np_calls() { np link read --id 7; kubectl get pods; }
  mock_on np 'link read*' --stdout 'one'
  mock_on kubectl 'get pods' --stdout 'two'
  run np_calls

  assert_output <<'EOF'
one
two
EOF
  assert_calls $'np link read --id 7\nkubectl get pods'
  run -1 assert_output $'one\nthree'
  [[ "$output" == $'output (status=0) differs (-expected +actual):\n@@ -1,2 +1,2 @@\n one\n-three\n+two' ]] || false
  run -1 assert_calls 'np link read --id 7'
  [[ "$output" == $'calls differs (-expected +actual):\n@@ -1 +1,2 @@\n np link read --id 7\n+kubectl get pods' ]]
}
