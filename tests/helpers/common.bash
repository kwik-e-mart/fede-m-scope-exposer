#!/usr/bin/env bash

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

setup_common() {
  export REPO_ROOT
  export TEST_TMP="$BATS_TEST_TMPDIR"
  export MOCK_DIR="$TEST_TMP/mock-rules"
  export CALLS_FILE="$TEST_TMP/calls"
  mkdir -p "$MOCK_DIR"
  : > "$CALLS_FILE"
  export PATH="$REPO_ROOT/tests/mocks:$PATH"
}

mock_on() {
  local cmd="$1" pattern="$2"
  shift 2
  local stdout="" stderr="" rc=0
  while (( $# > 0 )); do
    case "$1" in
      --stdout) stdout="$2"; shift 2 ;;
      --stdout-file) stdout="$(<"$2")"; shift 2 ;;
      --stderr) stderr="$2"; shift 2 ;;
      --rc) rc="$2"; shift 2 ;;
      *) echo "mock_on: unknown option $1" >&2; return 1 ;;
    esac
  done

  local cmd_dir="$MOCK_DIR/$cmd" rule="" existing
  mkdir -p "$cmd_dir"
  for existing in "$cmd_dir"/*/; do
    existing="${existing%/}"
    if [[ -f "$existing/pattern" && "$(<"$existing/pattern")" == "$pattern" ]]; then
      rule="$existing"
      break
    fi
  done
  if [[ -z "$rule" ]]; then
    local count
    count=$(find "$cmd_dir" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
    rule=$(printf '%s/%04d' "$cmd_dir" "$count")
    mkdir -p "$rule/responses"
    printf '%s' "$pattern" > "$rule/pattern"
    echo 0 > "$rule/pos"
  fi

  local index response
  index=$(find "$rule/responses" -name '*.rc' | wc -l | tr -d ' ')
  response=$(printf '%s/responses/%04d' "$rule" "$index")
  if [[ -n "$stdout" ]]; then
    printf '%s\n' "$stdout" > "$response.out"
  else
    : > "$response.out"
  fi
  if [[ -n "$stderr" ]]; then
    printf '%s\n' "$stderr" > "$response.err"
  else
    : > "$response.err"
  fi
  echo "$rc" > "$response.rc"
}

mock_reset() {
  local cmd="$1" pattern="$2" rule
  for rule in "$MOCK_DIR/$cmd"/*/; do
    rule="${rule%/}"
    if [[ -f "$rule/pattern" && "$(<"$rule/pattern")" == "$pattern" ]]; then
      rm -f "$rule"/responses/*
      echo 0 > "$rule/pos"
    fi
  done
}

calls_of() {
  local cmd="$1" line
  while IFS= read -r line; do
    if [[ "$line" == "$cmd "* ]]; then
      printf '%s\n' "${line#"$cmd "}"
    fi
  done < "$CALLS_FILE"
}

run_step() {
  local step="$1" script="" previous
  shift
  for previous in "$@"; do
    script+="source '$previous' && "
  done
  script+="source '$step' && echo NEXT"
  run bash -c "$script"
}

assert_next() {
  local last=""
  if (( ${#lines[@]} > 0 )); then
    last="${lines[${#lines[@]}-1]}"
  fi
  if [[ "$status" -ne 0 || "$last" != "NEXT" ]]; then
    printf 'expected the next step to run (status=%s), output:\n%s\n' "$status" "$output" >&2
    return 1
  fi
}

assert_no_next() {
  local line
  for line in "${lines[@]}"; do
    if [[ "$line" == "NEXT" ]]; then
      printf 'expected the next step not to run (status=%s), output:\n%s\n' "$status" "$output" >&2
      return 1
    fi
  done
}

assert_same() {
  local what="$1" expected="$2" actual="$3"
  if [[ "$actual" != "$expected" ]]; then
    printf '%s differs (-expected +actual):\n' "$what" >&2
    diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") | tail -n +3 >&2 || true
    return 1
  fi
}

assert_output() {
  local expected
  if (( $# > 0 )); then expected="$1"; else expected="$(cat)"; fi
  assert_same "output (status=$status)" "$expected" "$output"
}

assert_calls() {
  local expected
  if (( $# > 0 )); then expected="$1"; else expected="$(cat)"; fi
  assert_same calls "$expected" "$(cat "$CALLS_FILE")"
}
