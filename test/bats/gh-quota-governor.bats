#!/usr/bin/env bats

# gh wrapper: serves `gh auth status` from cache and keeps background callers
# out of the last part of the REST quota (agents-backlog#2054).

load helper

setup() {
  setup_sandbox
  WRAPPER="${BATS_TEST_DIRNAME}/../../dot_local/bin/executable_gh"
  CALLS="${SANDBOX}/calls"
  SLEEPS="${SANDBOX}/sleeps"
  : >"${CALLS}"
  # The real gh. GH_STUB_RATE is "core_rem core_reset gql_rem gql_reset":
  # `api rate_limit` prints the core half, the governor's own rateLimit query
  # (`api graphql --include`) answers with the graphql half as X-RateLimit-*
  # headers, and GH_STUB_GQL_EXIT makes that answer an error with the same
  # headers. Everything else echoes its arguments and the umask. Every call is
  # recorded, one line each.
  stub_command gh '
printf "%s\n" "$*" >>"'"${CALLS}"'"
if [ "$1 $2" = "api rate_limit" ]; then
  [ -n "${GH_STUB_RATE:-}" ] || exit 1
  set -- $GH_STUB_RATE
  printf "%s %s\n" "$1" "$2"
  exit 0
fi
if [ "$1 $2 $3" = "api graphql --include" ]; then
  [ -n "${GH_STUB_RATE:-}" ] || exit 1
  set -- $GH_STUB_RATE
  printf "HTTP/2.0 200 OK\r\nX-Ratelimit-Remaining: %s\r\nX-Ratelimit-Reset: %s\r\nX-Ratelimit-Resource: graphql\r\n\r\n" "$3" "$4"
  printf "{\"data\":{\"rateLimit\":{\"remaining\":%s}}}\n" "$3"
  exit "${GH_STUB_GQL_EXIT:-0}"
fi
[ -n "${GH_STUB_OUT:-}" ] && printf "%s\n" "$GH_STUB_OUT"
printf "gh:%s\n" "$@"
printf "umask:%s\n" "$(umask)"
printf "err:%s\n" "$*" >&2
exit "${GH_STUB_EXIT:-0}"'
  stub_command sleep 'printf "%s\n" "$1" >>"'"${SLEEPS}"'"'
  mkdir -p "${SANDBOX}/.config/gh"
  printf 'github.com:\n  user: someone\n' >"${SANDBOX}/.config/gh/hosts.yml"
  export GH_CALL_LOG_DIR="${SANDBOX}/gh-calls"
  mkdir -p "${GH_CALL_LOG_DIR}"
  unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_HOST GH_STUB_OUT GH_QUOTA_CLASS GH_QUOTA_OFF GH_STUB_RATE GH_STUB_EXIT GH_STUB_GQL_EXIT
  NOW="$(date +%s)"
}

teardown() {
  teardown_sandbox
}

calls_of() {
  grep -c -- "$1" "${CALLS}" || true
}

rate() {
  # rate <core remaining> <graphql remaining>; both reset in 120 s.
  export GH_STUB_RATE="$1 $((NOW + 120)) $2 $((NOW + 120))"
}

@test "auth status is asked once and then served from cache, output and status intact" {
  run bash "${WRAPPER}" auth status --json hosts
  [ "$status" -eq 0 ]
  first="$output"

  run bash "${WRAPPER}" auth status --json hosts

  [ "$status" -eq 0 ]
  [ "$output" = "$first" ]
  [[ "$output" == *"err:auth status --json hosts"* ]]
  [ "$(calls_of '^auth status')" -eq 1 ]
}

@test "auth status --show-token is never cached" {
  bash "${WRAPPER}" auth status --show-token >/dev/null 2>&1
  bash "${WRAPPER}" auth status --show-token >/dev/null 2>&1

  [ "$(calls_of '^auth status')" -eq 2 ]
  ! grep -rq show-token "${SANDBOX}/.cache" 2>/dev/null
}

@test "a changed hosts.yml asks again" {
  bash "${WRAPPER}" auth status >/dev/null 2>&1
  printf 'github.com:\n  user: someone-else\n  extra: 1\n' >"${SANDBOX}/.config/gh/hosts.yml"

  bash "${WRAPPER}" auth status >/dev/null 2>&1

  [ "$(calls_of '^auth status')" -eq 2 ]
}

@test "a different token in the environment asks again" {
  GH_TOKEN=one bash "${WRAPPER}" auth status >/dev/null 2>&1
  GH_TOKEN=two bash "${WRAPPER}" auth status >/dev/null 2>&1

  [ "$(calls_of '^auth status')" -eq 2 ]
}

@test "a failed auth status is passed on and not cached" {
  run env GH_STUB_EXIT=1 bash "${WRAPPER}" auth status
  [ "$status" -eq 1 ]

  run bash "${WRAPPER}" auth status

  [ "$status" -eq 0 ]
  [ "$(calls_of '^auth status')" -eq 2 ]
}

@test "an expired cache entry asks again" {
  bash "${WRAPPER}" auth status >/dev/null 2>&1

  GH_AUTH_STATUS_TTL=0 bash "${WRAPPER}" auth status >/dev/null 2>&1

  [ "$(calls_of '^auth status')" -eq 2 ]
}

@test "plenty of quota: the call runs at once" {
  rate 4000 4000

  run env GH_QUOTA_CLASS=background bash "${WRAPPER}" api repos/a/b

  [ "$status" -eq 0 ]
  [ "${lines[0]}" = gh:api ]
  [ ! -e "${SLEEPS}" ]
}

@test "a background caller below the reserve waits for the reset, then runs" {
  rate 1000 4000

  run env GH_QUOTA_CLASS=background bash "${WRAPPER}" api repos/a/b

  [ "$status" -eq 0 ]
  [[ "$output" == *"gh:repos/a/b"* ]]
  [[ "$output" == *"waiting"* ]]
  wait_s="$(cat "${SLEEPS}")"
  [ "$wait_s" -ge 115 ] && [ "$wait_s" -le 122 ]
  grep -q $'\tbackground\t.*waited core remaining=1000' "${GH_CALL_LOG_DIR}"/waits-*.log
}

@test "an interactive caller may use the reserve" {
  rate 1000 4000

  run env GH_QUOTA_CLASS=interactive bash "${WRAPPER}" api repos/a/b

  [ "$status" -eq 0 ]
  [ ! -e "${SLEEPS}" ]
}

@test "an interactive caller below the floor waits too" {
  rate 10 4000

  run env GH_QUOTA_CLASS=interactive bash "${WRAPPER}" api repos/a/b

  [ "$status" -eq 0 ]
  [ -s "${SLEEPS}" ]
}

@test "Omnigent's host below the reserve is refused at once with GitHub's wording" {
  rate 1000 4000

  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api repos/a/b

  [ "$status" -eq 1 ]
  [[ "$output" == "API rate limit exceeded"* ]]
  [ ! -e "${SLEEPS}" ]
  [ "$(calls_of '^api repos/a/b')" -eq 0 ]
  grep -q $'\thost\t.*refused core' "${GH_CALL_LOG_DIR}"/waits-*.log
}

@test "waits and refusals use UTC timestamps and UTC filenames in Yerevan" {
  rate 1000 4000
  for class in host background; do
    before="$(date -u +%s)"
    run env TZ=Asia/Yerevan GH_QUOTA_CLASS="$class" bash "${WRAPPER}" api repos/a/b
    after="$(date -u +%s)"
    if [ "$class" = host ]; then [ "$status" -eq 1 ]; else [ "$status" -eq 0 ]; fi
    file="$(grep -l $'\t'"$class"$'\t' "${GH_CALL_LOG_DIR}"/waits-*.log)"
    stamp="$(tail -n 1 "$file" | cut -f 1)"
    epoch="$(date -u -d "$stamp" +%s)"
    [ "$epoch" -ge "$before" ] && [ "$epoch" -le "$after" ]
    [ "$(basename "$file")" = "waits-${stamp:0:10}.log" ]
  done
}

@test "a graphql call is judged by the graphql bucket" {
  rate 0 4000

  run env GH_QUOTA_CLASS=background bash "${WRAPPER}" pr view 1

  [ "$status" -eq 0 ]
  [ ! -e "${SLEEPS}" ]

  run env GH_QUOTA_CLASS=background bash "${WRAPPER}" api graphql -f query=x

  [ "$status" -eq 0 ]
  [ ! -e "${SLEEPS}" ]
}

@test "the graphql bucket is read from rateLimit's headers, not from rate_limit" {
  rate 4000 1000

  run env GH_QUOTA_CLASS=background bash "${WRAPPER}" pr view 1

  [ "$status" -eq 0 ]
  [ -s "${SLEEPS}" ]
  grep -q $'\tbackground\t.*waited graphql remaining=1000' "${GH_CALL_LOG_DIR}"/waits-*.log
  [ "$(calls_of '^api graphql --include --hostname github.com -f query={rateLimit{remaining}}$')" -eq 1 ]
}

@test "Omnigent's host below the graphql reserve is refused" {
  rate 4000 1000

  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api graphql -f query=x

  [ "$status" -eq 1 ]
  [[ "$output" == "API rate limit exceeded"* ]]
  [ "$(calls_of '^api graphql -f query=x')" -eq 0 ]
}

@test "an exhausted graphql bucket answering with an error is still read" {
  rate 4000 0
  export GH_STUB_GQL_EXIT=1

  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr view 1

  [ "$status" -eq 1 ]
  [[ "$output" == "API rate limit exceeded"* ]]
}

@test "an unreadable graphql bucket leaves graphql calls alone and core governed" {
  rate 1000 0
  stub_command gh '
printf "%s\n" "$*" >>"'"${CALLS}"'"
if [ "$1 $2" = "api rate_limit" ]; then set -- $GH_STUB_RATE; printf "%s %s\n" "$1" "$2"; exit 0; fi
if [ "$1 $2" = "api graphql" ] && [ "$3" = --include ]; then echo "HTTP/2.0 502 Bad Gateway"; exit 1; fi
printf "gh:%s\n" "$@"'

  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr view 1
  [ "$status" -eq 0 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api repos/a/b
  [ "$status" -eq 1 ]
}

@test "the quota is read once for many calls" {
  rate 4000 4000

  bash "${WRAPPER}" api repos/a/b >/dev/null 2>&1
  bash "${WRAPPER}" api repos/a/c >/dev/null 2>&1
  bash "${WRAPPER}" api repos/a/d >/dev/null 2>&1

  [ "$(calls_of '^api rate_limit')" -eq 1 ]
}

@test "unknown quota does not stop the call" {
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api repos/a/b

  [ "$status" -eq 0 ]
  [ "${lines[0]}" = gh:api ]
}

@test "GH_QUOTA_OFF=1 reads no quota and caches nothing" {
  rate 0 0

  run env GH_QUOTA_OFF=1 GH_QUOTA_CLASS=host bash "${WRAPPER}" api repos/a/b
  [ "$status" -eq 0 ]
  GH_QUOTA_OFF=1 bash "${WRAPPER}" auth status >/dev/null 2>&1
  GH_QUOTA_OFF=1 bash "${WRAPPER}" auth status >/dev/null 2>&1

  [ "$(calls_of '^api rate_limit')" -eq 0 ]
  [ "$(calls_of '^auth status')" -eq 2 ]
}

@test "calls that spend no quota are not governed" {
  rate 0 0

  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api rate_limit
  [ "$status" -eq 0 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" --version
  [ "$status" -eq 0 ]
}

@test "the real gh runs with the caller's umask" {
  rate 4000 4000

  run sh -c "umask 022; bash '${WRAPPER}' pr checkout 1"

  [ "$status" -eq 0 ]
  [[ "$output" == *"umask:0022"* ]]
}

@test "the cache is private to the user" {
  bash "${WRAPPER}" auth status >/dev/null 2>&1

  [ "$(stat -c %a "${SANDBOX}/.cache/gh-wrapper/auth-status")" = 700 ]
  for f in "${SANDBOX}"/.cache/gh-wrapper/auth-status/*; do
    [ "$(stat -c %a "$f")" = 600 ]
  done
}

@test "a gh whose parent is Omnigent's host process is refused below the reserve" {
  rate 1000 4000
  cp "$(command -v bash)" "${SANDBOX}/omnigent"

  run "${SANDBOX}/omnigent" -c "bash '${WRAPPER}' api repos/a/b; true"

  [[ "$output" == "API rate limit exceeded"* ]]
  [ "$(calls_of '^api repos/a/b')" -eq 0 ]
}

@test "a gh started anywhere under dagu waits as background" {
  rate 1000 4000
  cp "$(command -v bash)" "${SANDBOX}/dagu"

  run "${SANDBOX}/dagu" -c "bash -c \"bash '${WRAPPER}' api repos/a/b; true\"; true"

  [ -s "${SLEEPS}" ]
  [ "$(calls_of '^api repos/a/b')" -eq 1 ]
}

@test "an agent's shell is interactive and uses the reserve" {
  rate 1000 4000

  run bash -c "bash '${WRAPPER}' api repos/a/b; true"

  [ ! -e "${SLEEPS}" ]
  [ "$(calls_of '^api repos/a/b')" -eq 1 ]
}

@test "no spelling of --show-token is cached" {
  for flags in "-t" "-at" "-t=true" "--show-token" "--show-token=true" "--json hosts -t=true"; do
    # shellcheck disable=SC2086
    bash "${WRAPPER}" auth status $flags >/dev/null 2>&1
    # shellcheck disable=SC2086
    bash "${WRAPPER}" auth status $flags >/dev/null 2>&1
  done

  [ "$(calls_of '^auth status')" -eq 12 ]
  [ -z "$(ls "${SANDBOX}/.cache/gh-wrapper/auth-status" 2>/dev/null)" ]
}

@test "a template or jq filter on auth status is not cached" {
  bash "${WRAPPER}" auth status --json hosts --jq . >/dev/null 2>&1
  bash "${WRAPPER}" auth status --json hosts --jq . >/dev/null 2>&1

  [ "$(calls_of '^auth status')" -eq 2 ]
}

@test "--hostname <host> and --active are cached" {
  bash "${WRAPPER}" auth status --active --hostname github.com >/dev/null 2>&1
  bash "${WRAPPER}" auth status --active --hostname github.com >/dev/null 2>&1

  [ "$(calls_of '^auth status')" -eq 1 ]
}

@test "--json reporting a host in error is not cached, though gh exits 0" {
  export GH_STUB_OUT='{"hosts":{"github.com":[{"state":"error","login":"a"},{"state":"success","login":"a"}]}}'
  bash "${WRAPPER}" auth status --json hosts >/dev/null 2>&1
  bash "${WRAPPER}" auth status --json hosts >/dev/null 2>&1

  [ "$(calls_of '^auth status')" -eq 2 ]
}

@test "--json with every host in success is cached" {
  export GH_STUB_OUT='{"hosts":{"github.com":[{"state":"success","login":"a"},{"state": "success","login":"a"}]}}'
  bash "${WRAPPER}" auth status --json hosts >/dev/null 2>&1
  run bash "${WRAPPER}" auth status --json hosts

  [ "$(calls_of '^auth status')" -eq 1 ]
  [[ "$output" == *'"login":"a"'* ]]
}

@test "a different enterprise token asks again" {
  GH_ENTERPRISE_TOKEN=one bash "${WRAPPER}" auth status >/dev/null 2>&1
  GH_ENTERPRISE_TOKEN=two bash "${WRAPPER}" auth status >/dev/null 2>&1

  [ "$(calls_of '^auth status')" -eq 2 ]
}

@test "the real gh behind a cache miss runs with the caller's umask" {
  run sh -c "umask 022; bash '${WRAPPER}' auth status"

  [[ "$output" == *"umask:0022"* ]]
}

@test "help is never governed" {
  rate 0 0

  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr view --help
  [ "$status" -eq 0 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api -h
  [ "$status" -eq 0 ]
}

@test "another GitHub host is not judged by github.com's quota" {
  rate 0 0

  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api --hostname ghe.example.test user
  [ "$status" -eq 0 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api --hostname=ghe.example.test user
  [ "$status" -eq 0 ]
  run env GH_HOST=ghe.example.test GH_QUOTA_CLASS=host bash "${WRAPPER}" api user
  [ "$status" -eq 0 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api --hostname github.com user
  [ "$status" -eq 1 ]
}

@test "a hung rate_limit read does not hold the call" {
  stub_command gh '
printf "%s\n" "$*" >>"'"${CALLS}"'"
if [ "$1 $2" = "api rate_limit" ]; then exec /bin/sleep 30; fi
printf "gh:%s\n" "$@"'

  start=$(date +%s)
  run env GH_QUOTA_REFRESH_TIMEOUT=1 GH_QUOTA_CLASS=host bash "${WRAPPER}" api repos/a/b

  [ "$status" -eq 0 ]
  [ $(($(date +%s) - start)) -lt 10 ]
}

@test "forced colour is never cached" {
  GH_FORCE_TTY=80 bash "${WRAPPER}" auth status >/dev/null 2>&1
  GH_FORCE_TTY=80 bash "${WRAPPER}" auth status >/dev/null 2>&1
  CLICOLOR_FORCE=1 bash "${WRAPPER}" auth status >/dev/null 2>&1

  [ "$(calls_of '^auth status')" -eq 3 ]
}

@test "a generation that vanished under a reader falls back to the real gh" {
  bash "${WRAPPER}" auth status >/dev/null 2>&1
  rm -f "${SANDBOX}"/.cache/gh-wrapper/auth-status/*.out

  run bash "${WRAPPER}" auth status

  [ "$status" -eq 0 ]
  [[ "$output" == *"gh:auth"* ]]
  [ "$(calls_of '^auth status')" -eq 2 ]
}

@test "a short TTL caller does not prune what others still read" {
  bash "${WRAPPER}" auth status >/dev/null 2>&1
  touch -d '-10 minutes' "${SANDBOX}"/.cache/gh-wrapper/auth-status/*

  GH_AUTH_STATUS_TTL=0 bash "${WRAPPER}" auth status >/dev/null 2>&1
  run env GH_AUTH_STATUS_TTL=3600 bash "${WRAPPER}" auth status

  [ "$status" -eq 0 ]
  [[ "$output" == *"gh:auth"* ]]
}

@test "--help=true and a repo on another host are not governed" {
  rate 0 0

  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr view --help=true
  [ "$status" -eq 0 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr diff 1 -R ghe.example.test/o/r
  [ "$status" -eq 0 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr diff 1 --repo=ghe.example.test/o/r
  [ "$status" -eq 0 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr diff 1 -R github.com/o/r
  [ "$status" -eq 1 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr diff 1 -R o/r
  [ "$status" -eq 1 ]
}

@test "--help=false and -R=github.com/o/r stay governed" {
  rate 1000 4000

  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" api user --help=false
  [ "$status" -eq 1 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr diff 1 -R=github.com/o/r
  [ "$status" -eq 1 ]
  run env GH_QUOTA_CLASS=host bash "${WRAPPER}" pr diff 1 -R=ghe.example.test/o/r
  [ "$status" -eq 0 ]
}
