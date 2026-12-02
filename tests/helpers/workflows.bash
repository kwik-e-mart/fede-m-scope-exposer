#!/usr/bin/env bash

SCOPES_FIXTURES="$REPO_ROOT/tests/fixtures/scopes"
SPIN_SCOPES_REFS=(v1.16.0 v1.17.0)
OVERRIDE_WORKFLOWS="$REPO_ROOT/custom-scope-override/deployment/workflows"

MERGE_STEPS_JQ='
def merge_or_append($s):
  if any(.steps[]; .name == $s.name) then . else .steps += [$s] end;
reduce $override[] as $s ({steps: $base, missing: []};
  if $s.before != "" or $s.after != "" then
    (first(.steps | to_entries[] | select(.value.name == $s.before or .value.name == $s.after)) // null) as $hit
    | if $hit == null then
        .missing += [$s] | merge_or_append($s)
      else
        (if $hit.value.name == $s.before then $hit.key else $hit.key + 1 end) as $i
        | .steps = .steps[:$i] + [$s] + .steps[$i:]
      end
  else
    merge_or_append($s)
  end)'

workflow_steps() {
  yq -o=json -I=0 '[.steps[]? | {"name": .name, "before": (.before // ""), "after": (.after // "")}]' "$1"
}

merge_steps() {
  jq -nc --argjson base "$1" --argjson override "$2" "$MERGE_STEPS_JQ"
}

resolve_base_workflow() {
  local ref="$1" name="$2" file include included steps='[]'
  file="$SCOPES_FIXTURES/$ref/$name.yaml"
  if [[ ! -f "$file" ]]; then
    echo "missing fixture $file" >&2
    return 1
  fi
  for include in $(yq '.include[]?' "$file"); do
    if [[ "$include" != */deployment/workflows/*.yaml ]]; then
      continue
    fi
    included=$(basename "$include" .yaml)
    included=$(resolve_base_workflow "$ref" "$included") || return 1
    steps=$(merge_steps "$steps" "$included" | jq -c '.steps')
  done
  merge_steps "$steps" "$(workflow_steps "$file")" | jq -c '.steps'
}

resolve_workflow() {
  local ref="$1" name="$2" override="${3:-$OVERRIDE_WORKFLOWS/$2.yaml}" base
  base=$(resolve_base_workflow "$ref" "$name") || return 1
  merge_steps "$base" "$(workflow_steps "$override")"
}

resolved_step_names() {
  resolve_workflow "$@" | jq -r '.steps[].name'
}

missing_anchors() {
  resolve_workflow "$@" | jq -r '.missing[] | "\(.name) \(if .before != "" then "before" else "after" end): \(if .before != "" then .before else .after end)"'
}
