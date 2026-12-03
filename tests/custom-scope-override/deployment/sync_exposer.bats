#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../../helpers/common'

SPEC=spec-exposer
NRN='organization=1:account=2:namespace=3:application=4:scope=5'
NOT_FOUND='{"error": "request failed with status 404: {\"code\":\"not_found\",\"message\":\"Link not found\"}"}'
NOT_ACTIVE='{"error": "request failed with status 400: {\"code\":\"bad_request\",\"message\":\"Only active links can execute custom actions\"}"}'
HEADER="LINK SPECIFICATION ID: $SPEC, SCOPE_NRN: $NRN"
PUBLIC='El scope es público, sincronizando el ingress público'
LIST_CALL="np link list --nrn $NRN --limit 200 --format json"
SPECS_CALL="np link specification action specification list --linkSpecificationId $SPEC --format json"

setup() {
  setup_common
  STEP="$REPO_ROOT/custom-scope-override/deployment/sync_exposer"
  export CONTEXT="{\"scope\":{\"nrn\":\"$NRN\"}}"
  export LINK_SPECIFICATION_ID="$SPEC"
  unset EXPOSER_LINK_WAIT_SECONDS EXPOSER_ACTION_WAIT_SECONDS EXPOSER_SYNC_AFTER_DELETE
  mock_on np 'link specification action specification list*' \
    --stdout '{"paging":{"offset":0,"limit":30,"total":2},"results":[{"id":"spec-other","slug":"other"},{"id":"spec-refresh","slug":"refresh"}]}'
}

link() {
  jq -nc --arg id "$1" --arg status "$2" --arg spec "${3:-$SPEC}" \
    '{id: $id, status: $status, specification_id: $spec}'
}

page() {
  local offset="$1" total="$2"
  shift 2
  jq -nc --argjson offset "$offset" --argjson total "$total" \
    '{paging: {offset: $offset, limit: 200, total: $total}, results: ($ARGS.positional | map(fromjson))}' \
    --args "$@"
}

links_are() {
  mock_on np 'link list*' --stdout "$(page 0 $# "$@")"
}

link_reads() {
  local id="$1" status
  shift
  for status in "$@"; do
    if [[ "$status" == 404 ]]; then
      mock_on np "link read --id $id *" --rc 1 --stdout "$NOT_FOUND"
    else
      mock_on np "link read --id $id *" --stdout "$(link "$id" "$status")"
    fi
  done
}

refresh_ends() {
  local id="$1" status
  shift
  mock_on np "link action create --linkId $id *" --stdout "{\"id\":\"action-$id\",\"status\":\"pending\"}"
  for status in "$@"; do
    mock_on np "link action read --linkId $id --id action-$id*" --stdout "{\"id\":\"action-$id\",\"status\":\"$status\"}"
  done
}

read_call() {
  echo "np link read --id $1 --format json"
}

create_call() {
  echo "np link action create --linkId $1 --body {\"name\": \"refresh\", \"parameters\": {}, \"specification_id\": \"spec-refresh\"} --format json"
}

action_read_call() {
  echo "np link action read --linkId $1 --id action-$1 --format json"
}

safe_failure() {
  echo "❌ No se pudo sincronizar el exposer ($1). Las dos versiones siguen activas. ${2:-Cuando el link vuelva a active, reintentá el paso o hacé rollback.}"
}

deleted_failure() {
  echo "❌ No se pudo sincronizar el exposer ($1). El deployment ya se borró y el exposer puede seguir apuntando a esa versión. Cuando el link esté active, ejecutá su refresh."
}

refreshed() {
  cat <<EOF
Refresh action-$1 creado para el link $1
Refresh action-$1 del link $1 en estado success a los 0s
✅ Ingress público sincronizado para el link $1
EOF
}

@test "scope without an exposer link is not public and the workflow continues" {
  links_are "$(link other-link active spec-other)"

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
El scope no es público, no hay ingress público que sincronizar
NEXT
EOF
  assert_calls "$LIST_CALL"
}

@test "active link with a successful refresh" {
  links_are "$(link L1 active)"
  refresh_ends L1 in_progress success

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
Refresh action-L1 del link L1 en estado in_progress a los 0s
Refresh action-L1 del link L1 en estado success a los 5s
✅ Ingress público sincronizado para el link L1
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$SPECS_CALL
$(create_call L1)
$(action_read_call L1)
sleep 5
$(action_read_call L1)
EOF
}

@test "active link with a failed refresh fails the step" {
  links_are "$(link L1 active)"
  refresh_ends L1 in_progress failed

  run_step "$STEP"

  assert_no_next
  [[ "$status" -ne 0 ]] || false
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
Refresh action-L1 del link L1 en estado in_progress a los 0s
Refresh action-L1 del link L1 en estado failed a los 5s
$(safe_failure "link L1 en estado active; refresh action-L1 failed")
EOF
}

@test "after the delete a failure does not claim both versions are alive" {
  export EXPOSER_SYNC_AFTER_DELETE=true
  links_are "$(link L1 active)"
  refresh_ends L1 failed

  run_step "$STEP"

  assert_no_next
  [[ "$status" -ne 0 ]] || false
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
Refresh action-L1 del link L1 en estado failed a los 0s
$(deleted_failure "link L1 en estado active; refresh action-L1 failed")
EOF
}

@test "after the delete a link list error gives the same hint" {
  export EXPOSER_SYNC_AFTER_DELETE=true
  mock_on np 'link list*' --rc 1 --stdout '{"error": "request failed with status 500: internal error"}'

  run_step "$STEP"

  assert_no_next
  [[ "$status" -ne 0 ]] || false
  assert_output <<EOF
$HEADER
No se pudieron listar los links de $NRN: {"error": "request failed with status 500: internal error"}
$(deleted_failure "no se pudieron leer los links del scope")
EOF
}

@test "cancelled refresh fails the step" {
  links_are "$(link L1 active)"
  refresh_ends L1 cancelled

  run_step "$STEP"

  assert_no_next
  [[ "$status" -ne 0 ]] || false
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
Refresh action-L1 del link L1 en estado cancelled a los 0s
$(safe_failure "link L1 en estado active; refresh action-L1 cancelled")
EOF
}

@test "updating link that becomes active after 30 s is refreshed" {
  links_are "$(link L1 updating)"
  link_reads L1 updating updating updating updating updating updating active
  refresh_ends L1 success

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado updating
$(for s in 0 5 10 15 20 25; do echo "Link L1 en estado updating a los ${s}s"; done)
Link L1 en estado active a los 30s
$(refreshed L1)
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$(read_call L1)
$(for i in 1 2 3 4 5 6; do echo 'sleep 5'; read_call L1; done)
$SPECS_CALL
$(create_call L1)
$(action_read_call L1)
EOF
}

@test "pending, pending_create and creating links are awaited too" {
  links_are "$(link L1 pending)" "$(link L2 pending_create)" "$(link L3 creating)"
  link_reads L1 active
  link_reads L2 active
  link_reads L3 active
  refresh_ends L1 success
  refresh_ends L2 success
  refresh_ends L3 success

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado pending
Link L1 en estado active a los 0s
$(refreshed L1)
Link L2 del exposer en estado pending_create
Link L2 en estado active a los 0s
$(refreshed L2)
Link L3 del exposer en estado creating
Link L3 en estado active a los 0s
$(refreshed L3)
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$(read_call L1)
$SPECS_CALL
$(create_call L1)
$(action_read_call L1)
$(read_call L2)
$(create_call L2)
$(action_read_call L2)
$(read_call L3)
$(create_call L3)
$(action_read_call L3)
EOF
}

@test "updating link that never changes fails when the wait limit expires" {
  links_are "$(link L1 updating)"
  link_reads L1 updating

  run_step "$STEP"

  assert_no_next
  [[ "$status" -ne 0 ]] || false
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado updating
$(for s in $(seq 0 5 360); do echo "Link L1 en estado updating a los ${s}s"; done)
$(safe_failure "link L1 en estado updating; tope de 360s (EXPOSER_LINK_WAIT_SECONDS) vencido")
EOF
  assert_calls <<EOF
$LIST_CALL
$(read_call L1)
$(for i in $(seq 72); do echo 'sleep 5'; read_call L1; done)
EOF
}

@test "link wait limit comes from EXPOSER_LINK_WAIT_SECONDS" {
  export EXPOSER_LINK_WAIT_SECONDS=20
  links_are "$(link L1 updating)"
  link_reads L1 updating

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado updating
$(for s in 0 5 10 15 20; do echo "Link L1 en estado updating a los ${s}s"; done)
$(safe_failure "link L1 en estado updating; tope de 20s (EXPOSER_LINK_WAIT_SECONDS) vencido")
EOF
  assert_calls <<EOF
$LIST_CALL
$(read_call L1)
$(for i in 1 2 3 4; do echo 'sleep 5'; read_call L1; done)
EOF
}

@test "invalid wait limit fails the step" {
  export EXPOSER_LINK_WAIT_SECONDS=abc
  links_are "$(link L1 active)"
  refresh_ends L1 success

  run_step "$STEP"

  assert_no_next
  assert_output "❌ EXPOSER_LINK_WAIT_SECONDS debe ser un número entero de segundos, se recibió 'abc'"
}

@test "failed link fails immediately" {
  links_are "$(link L1 failed)"

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado failed
$(safe_failure "link L1 en estado failed")
EOF
  assert_calls "$LIST_CALL"
}

@test "cancelled or unknown link status fails" {
  links_are "$(link L1 cancelled)"

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado cancelled
$(safe_failure "link L1 en estado cancelled")
EOF
}

@test "np link list error fails and never reports not public" {
  mock_on np 'link list*' --rc 1 --stdout '{"error": "request failed with status 500: internal error"}'

  run_step "$STEP"

  assert_no_next
  [[ "$status" -ne 0 ]] || false
  assert_output <<EOF
$HEADER
No se pudieron listar los links de $NRN: {"error": "request failed with status 500: internal error"}
$(safe_failure "no se pudieron leer los links del scope" "Reintentá el paso o hacé rollback.")
EOF
}

@test "np link list without .results fails and never reports not public" {
  mock_on np 'link list*' --stdout '{"paging":{"offset":0,"limit":200,"total":0}}'

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
Respuesta inválida al listar los links de $NRN: {"paging":{"offset":0,"limit":200,"total":0}}
$(safe_failure "no se pudieron leer los links del scope" "Reintentá el paso o hacé rollback.")
EOF
}

links_with_others() {
  local count="$1" others=() i
  shift
  for i in $(seq 1 "$count"); do
    others+=("$(link "other-$i" active spec-other)")
  done
  jq -nc '{results: ($ARGS.positional | map(fromjson))}' --args "${others[@]}" "$@"
}

@test "link list is a single call of 200 without offset" {
  links_are "$(link L1 active)"
  refresh_ends L1 success

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
$(refreshed L1)
NEXT
EOF
  assert_calls <<EOF
np link list --nrn $NRN --limit 200 --format json
$SPECS_CALL
$(create_call L1)
$(action_read_call L1)
EOF
}

@test "199 links are read and the exposer link is synchronized" {
  mock_on np 'link list*' --stdout "$(links_with_others 198 "$(link L1 active)")"
  refresh_ends L1 success

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
$(refreshed L1)
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$SPECS_CALL
$(create_call L1)
$(action_read_call L1)
EOF
}

@test "exactly 200 links fails because the read may be truncated" {
  mock_on np 'link list*' --stdout "$(links_with_others 200)"

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
La lista de links de $NRN trajo 200 links, el máximo de una lectura; no se puede confirmar que esté completa
$(safe_failure "no se pudieron leer los links del scope" "Reintentá el paso o hacé rollback.")
EOF
  assert_calls "$LIST_CALL"
}

@test "refresh rejected with 400 waits for active and retries" {
  links_are "$(link L1 active)"
  mock_on np 'link action create --linkId L1 *' --rc 1 --stdout "$NOT_ACTIVE"
  mock_on np 'link action create --linkId L1 *' --stdout '{"id":"action-L1","status":"pending"}'
  link_reads L1 updating active
  mock_on np 'link action read --linkId L1 --id action-L1*' --stdout '{"id":"action-L1","status":"success"}'

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
El link L1 dejó de estar active antes del refresh (intento 1); se espera de nuevo
Link L1 en estado updating a los 0s
Link L1 en estado active a los 5s
$(refreshed L1)
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$SPECS_CALL
$(create_call L1)
$(read_call L1)
sleep 5
$(read_call L1)
$(create_call L1)
$(action_read_call L1)
EOF
}

@test "refresh creation error other than not active fails" {
  links_are "$(link L1 active)"
  mock_on np 'link action create --linkId L1 *' --rc 1 --stdout '{"error": "request failed with status 403: forbidden"}'

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
No se pudo crear el refresh del link L1: {"error": "request failed with status 403: forbidden"}
$(safe_failure "link L1 en estado active; no se pudo crear el refresh")
EOF
  assert_calls <<EOF
$LIST_CALL
$SPECS_CALL
$(create_call L1)
EOF
}

@test "two exposer links where the first fails keeps the error" {
  links_are "$(link L1 active)" "$(link L2 active)"
  refresh_ends L1 failed
  refresh_ends L2 success

  run_step "$STEP"

  assert_no_next
  [[ "$status" -ne 0 ]] || false
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
Refresh action-L1 del link L1 en estado failed a los 0s
$(safe_failure "link L1 en estado active; refresh action-L1 failed")
EOF
}

@test "deleting link that disappears needs no synchronization" {
  links_are "$(link L1 deleting)"
  link_reads L1 deleting deleting 404

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado deleting
Link L1 en estado deleting a los 0s
Link L1 en estado deleting a los 5s
Link L1 ya no existe a los 10s
Link L1 eliminado, no hay nada que sincronizar
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$(read_call L1)
sleep 5
$(read_call L1)
sleep 5
$(read_call L1)
EOF
}

@test "archiving link that ends archived needs no synchronization" {
  links_are "$(link L1 archiving)"
  link_reads L1 archiving archived

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado archiving
Link L1 en estado archiving a los 0s
Link L1 en estado archived a los 5s
Link L1 eliminado, no hay nada que sincronizar
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$(read_call L1)
sleep 5
$(read_call L1)
EOF
}

@test "deleting link that never disappears fails when the wait limit expires" {
  export EXPOSER_LINK_WAIT_SECONDS=10
  links_are "$(link L1 deleting)"
  link_reads L1 deleting

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado deleting
Link L1 en estado deleting a los 0s
Link L1 en estado deleting a los 5s
Link L1 en estado deleting a los 10s
$(safe_failure "link L1 en estado deleting; tope de 10s (EXPOSER_LINK_WAIT_SECONDS) vencido" "Cuando el link termine de borrarse, reintentá el paso o hacé rollback.")
EOF
}

@test "updating link that disappears fails without showing an internal state" {
  links_are "$(link L1 updating)"
  link_reads L1 404

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado updating
Link L1 ya no existe a los 0s
$(safe_failure "link L1 ya no existe; se esperaba que pasara a active" "Reintentá el paso o hacé rollback.")
EOF
}

@test "archiving link that never disappears asks to wait for the archive" {
  export EXPOSER_LINK_WAIT_SECONDS=0
  links_are "$(link L1 archiving)"
  link_reads L1 archiving

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado archiving
Link L1 en estado archiving a los 0s
$(safe_failure "link L1 en estado archiving; tope de 0s (EXPOSER_LINK_WAIT_SECONDS) vencido" "Cuando el link termine de archivarse, reintentá el paso o hacé rollback.")
EOF
}

@test "deleted and archived links are ignored" {
  links_are "$(link L1 deleted)" "$(link L2 archived)" "$(link L3 active)"
  refresh_ends L3 success

  run_step "$STEP"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado deleted
Link L1 ignorado
Link L2 del exposer en estado archived
Link L2 ignorado
Link L3 del exposer en estado active
$(refreshed L3)
NEXT
EOF
  assert_calls <<EOF
$LIST_CALL
$SPECS_CALL
$(create_call L3)
$(action_read_call L3)
EOF
}

@test "missing refresh action specification fails" {
  rm -rf "$MOCK_DIR/np"
  mock_on np 'link specification action specification list*' \
    --stdout '{"paging":{"offset":0,"limit":30,"total":1},"results":[{"id":"spec-other","slug":"other"}]}'
  links_are "$(link L1 active)"
  refresh_ends L1 success

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
$(safe_failure "link L1 en estado active; la link specification $SPEC no tiene la action refresh")
EOF
  assert_calls <<EOF
$LIST_CALL
$SPECS_CALL
EOF
}

@test "action read error fails the step" {
  links_are "$(link L1 active)"
  mock_on np 'link action create --linkId L1 *' --stdout '{"id":"action-L1","status":"pending"}'
  mock_on np 'link action read*' --rc 1 --stdout '{"error": "request failed with status 500: boom"}'

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
No se pudo leer el refresh action-L1 del link L1: {"error": "request failed with status 500: boom"}
$(safe_failure "link L1 en estado active; no se pudo leer el refresh action-L1")
EOF
  assert_calls <<EOF
$LIST_CALL
$SPECS_CALL
$(create_call L1)
$(action_read_call L1)
EOF
}

@test "action with an unexpected status fails the step" {
  links_are "$(link L1 active)"
  refresh_ends L1 weird

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
Refresh action-L1 del link L1 en estado weird a los 0s
$(safe_failure "link L1 en estado active; refresh action-L1 en estado inesperado 'weird'")
EOF
  assert_calls <<EOF
$LIST_CALL
$SPECS_CALL
$(create_call L1)
$(action_read_call L1)
EOF
}

@test "action that never finishes fails at EXPOSER_ACTION_WAIT_SECONDS" {
  export EXPOSER_ACTION_WAIT_SECONDS=30
  links_are "$(link L1 active)"
  refresh_ends L1 in_progress

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
$(for s in 0 5 10 15 20 25 30; do echo "Refresh action-L1 del link L1 en estado in_progress a los ${s}s"; done)
$(safe_failure "link L1 en estado active; refresh action-L1 sigue in_progress tras el tope de 30s (EXPOSER_ACTION_WAIT_SECONDS)")
EOF
  assert_calls <<EOF
$LIST_CALL
$SPECS_CALL
$(create_call L1)
$(action_read_call L1)
$(for i in 1 2 3 4 5 6; do echo 'sleep 5'; action_read_call L1; done)
EOF
}

@test "works after a previous step enabled set -euo pipefail" {
  printf 'set -euo pipefail\n' > "$TEST_TMP/strict"
  links_are "$(link L1 updating)"
  link_reads L1 active
  refresh_ends L1 success

  run_step "$STEP" "$TEST_TMP/strict"

  assert_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado updating
Link L1 en estado active a los 0s
$(refreshed L1)
NEXT
EOF
}

@test "values.yaml defines the wait limits" {
  local values="$REPO_ROOT/custom-scope-override/values.yaml"
  [[ "$(yq '.configuration.EXPOSER_LINK_WAIT_SECONDS' "$values")" == 360 ]] || false
  [[ "$(yq '.configuration.EXPOSER_ACTION_WAIT_SECONDS' "$values")" == 1050 ]]
}

@test "does not filter by status nor iterate with a pipe into while" {
  run grep -nE -- '--status active|\| *while' "$STEP"
  [[ "$status" -eq 1 ]] || false
  assert_output ''
}
