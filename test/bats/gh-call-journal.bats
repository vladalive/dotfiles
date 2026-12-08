#!/usr/bin/env bats

# gh wrapper: runs the real gh and, while the journal directory exists,
# appends one line per call - without flag values.

load helper

setup() {
  setup_sandbox
  WRAPPER="${BATS_TEST_DIRNAME}/../../dot_local/bin/executable_gh"
  LOG_DIR="${SANDBOX}/gh-calls"
  # The real gh: prints its arguments, one per line, and fails when told to.
  stub_command gh 'printf "gh:%s\n" "$@"; [ "${GH_STUB_FAIL:-}" = 1 ] && exit 3; exit 0'
  export GH_CALL_LOG_DIR="${LOG_DIR}"
}

teardown() {
  teardown_sandbox
}

journal() {
  cat "${LOG_DIR}"/*.tsv
}

@test "passes arguments, output and exit status through to the real gh" {
  mkdir -p "${LOG_DIR}"

  run env GH_STUB_FAIL=1 bash "${WRAPPER}" pr list --repo a/b

  [ "$status" -eq 3 ]
  [ "${lines[0]}" = gh:pr ]
  [ "${lines[3]}" = gh:a/b ]
}

@test "writes nothing when the journal directory does not exist" {
  run bash "${WRAPPER}" pr list

  [ "$status" -eq 0 ]
  [ ! -e "${LOG_DIR}" ]
}

@test "journals one line: UTC time, pid, callers, cwd and the command words" {
  mkdir -p "${LOG_DIR}"
  cd "${SANDBOX}"

  run bash "${WRAPPER}" pr list --repo a/b --json number

  [ "$status" -eq 0 ]
  [ "$(journal | wc -l)" -eq 1 ]
  line="$(journal)"
  [[ "$line" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$'\t'[0-9]+$'\t' ]]
  [[ "$line" == *$'\t'"${SANDBOX}"$'\t'"pr list" ]]
  [ -f "${LOG_DIR}/${line:0:10}.tsv" ]
}

@test "journals in UTC whatever TZ the caller has" {
  mkdir -p "${LOG_DIR}"
  before="$(date -u +%Y-%m-%dT%H:%M)"

  run env TZ=Pacific/Kiritimati bash "${WRAPPER}" pr list

  [ "$status" -eq 0 ]
  after="$(date -u +%Y-%m-%dT%H:%M)"
  stamp="$(journal | cut -f1)"
  [[ "${stamp:0:16}" == "${before}" || "${stamp:0:16}" == "${after}" ]]
}

@test "gh api journals the endpoint without its query string or field values" {
  mkdir -p "${LOG_DIR}"

  run bash "${WRAPPER}" api 'repos/a/b/pulls/1/comments?per_page=100&access_token=SECRET' -f query=SECRET -H 'Authorization: token SECRET'

  [ "$status" -eq 0 ]
  [[ "$(journal)" == *$'\t'"api repos/a/b/pulls/1/comments" ]]
  ! journal | grep -q SECRET
}

@test "gh api graphql journals only the endpoint, not the query text" {
  mkdir -p "${LOG_DIR}"

  run bash "${WRAPPER}" api graphql -f query='{ viewer { login } }' -F id=SECRET

  [ "$status" -eq 0 ]
  [[ "$(journal)" == *$'\t'"api graphql" ]]
  ! journal | grep -q SECRET
}

@test "an unwritable journal does not stop the call" {
  mkdir -p "${LOG_DIR}"
  chmod 500 "${LOG_DIR}"

  run bash "${WRAPPER}" pr list

  chmod 700 "${LOG_DIR}"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = gh:pr ]
}

@test "gh api journals the endpoint that follows --hostname and other flags" {
  mkdir -p "${LOG_DIR}"

  run bash "${WRAPPER}" api --hostname github.com -H 'Accept: x' repos/a/b/pulls/1 --jq .user

  [ "$status" -eq 0 ]
  [[ "$(journal)" == *$'\t'"api repos/a/b/pulls/1" ]]
}

@test "gh api --hostname graphql journals as graphql" {
  mkdir -p "${LOG_DIR}"

  run bash "${WRAPPER}" api --hostname github.com graphql --cache 30s -f query=SECRET

  [[ "$(journal)" == *$'\t'"api graphql" ]]
  ! journal | grep -q SECRET
}

@test "gh api --paginate is marked, wherever the flag stands" {
  mkdir -p "${LOG_DIR}"

  run bash "${WRAPPER}" api --paginate --slurp 'repos/a/b/issues?state=all&per_page=100'
  run bash "${WRAPPER}" api 'repos/a/b/issues/1/comments?per_page=100' --hostname github.com --paginate

  [[ "$(journal | sed -n 1p)" == *$'\t'"api repos/a/b/issues +paginate" ]]
  [[ "$(journal | sed -n 2p)" == *$'\t'"api repos/a/b/issues/1/comments +paginate" ]]
}
