#!/usr/bin/env bats

# executable_gpg: PATH shim. It must skip every copy of itself, not only the
# one it was started as, so two shims on PATH cannot exec each other forever.

load helper

setup() {
  setup_sandbox
  SHIM_ONE="${SANDBOX}/one/gpg"
  SHIM_TWO="${SANDBOX}/two/gpg"
  REAL_GPG="${SANDBOX}/real/gpg"
  mkdir -p "${SANDBOX}/one" "${SANDBOX}/two" "${SANDBOX}/real"
  install -m 755 "${BATS_TEST_DIRNAME}/../../dot_local/bin/executable_gpg" "${SHIM_ONE}"
  install -m 755 "${BATS_TEST_DIRNAME}/../../dot_local/bin/executable_gpg" "${SHIM_TWO}"
  printf '#!/bin/sh\necho "real gpg:$*"\n' >"${REAL_GPG}"
  chmod +x "${REAL_GPG}"
}

teardown() {
  teardown_sandbox
}

@test "two copies of the shim on PATH reach the real gpg instead of looping" {
  command -v timeout >/dev/null || skip 'requires timeout'

  run env PATH="${SANDBOX}/one:${SANDBOX}/two:${SANDBOX}/real:${PATH}" \
    timeout 5 "${SHIM_ONE}" --version

  [ "$status" -eq 0 ]
  [ "$output" = 'real gpg:--version' ]
}
