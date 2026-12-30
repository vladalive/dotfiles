#!/usr/bin/env bats

# gh-wrapper-link and the wrapper's lookup when Homebrew's bin/gh points at it.

load helper

setup() {
  setup_sandbox
  SRC="${BATS_TEST_DIRNAME}/../../dot_local/bin"
  BREW="${SANDBOX}/brew"
  mkdir -p "${BREW}/Cellar/gh/1.0/bin" "${BREW}/bin" "${BREW}/opt" "${SANDBOX}/.local/bin"
  printf '#!/bin/sh\nprintf "real:%%s\\n" "$*"\n' >"${BREW}/Cellar/gh/1.0/bin/gh"
  chmod +x "${BREW}/Cellar/gh/1.0/bin/gh"
  ln -s ../Cellar/gh/1.0 "${BREW}/opt/gh"
  ln -s ../Cellar/gh/1.0/bin/gh "${BREW}/bin/gh"
  install -m 755 "${SRC}/executable_gh" "${SANDBOX}/.local/bin/gh"
  export GH_WRAPPER_BREW_PREFIX="${BREW}" GH_QUOTA_OFF=1 GH_CALL_LOG_DIR="${SANDBOX}/gh-calls"
  mkdir -p "${GH_CALL_LOG_DIR}"
  LINK="bash ${SRC}/executable_gh-wrapper-link"
}

teardown() {
  teardown_sandbox
}

@test "--check fails before the link and passes after it" {
  run ${LINK} --check
  [ "$status" -eq 1 ]

  run ${LINK}
  [ "$status" -eq 0 ]
  [ "$(readlink "${BREW}/bin/gh")" = "${SANDBOX}/.local/bin/gh" ]

  run ${LINK} --check
  [ "$status" -eq 0 ]
}

@test "linking twice changes nothing" {
  ${LINK} >/dev/null
  run ${LINK}

  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a service with Homebrew first in PATH goes through the wrapper to the real gh" {
  ${LINK} >/dev/null

  run env PATH="${BREW}/bin:${SANDBOX}/.local/bin:/usr/bin:/bin" gh pr list

  [ "$status" -eq 0 ]
  [ "$output" = "real:pr list" ]
  grep -q $'\tpr list$' "${GH_CALL_LOG_DIR}"/*.tsv
}

@test "a shell with ~/.local/bin first still reaches the real gh" {
  ${LINK} >/dev/null

  run env PATH="${SANDBOX}/.local/bin:${BREW}/bin:/usr/bin:/bin" gh pr list

  [ "$status" -eq 0 ]
  [ "$output" = "real:pr list" ]
}

@test "a different HOME does not make the wrapper execute itself" {
  mkdir -p "${SANDBOX}/other-home"
  ln -s /bin/bash "${SANDBOX}/.local/bin/bash"
  run -127 timeout 5 env HOME="${SANDBOX}/other-home" PATH="${SANDBOX}/.local/bin" gh --version

  [ "$status" -eq 127 ]
  [[ "$output" == *"gh wrapper: real gh not found on PATH"* ]]
}

@test "without the Homebrew gh there is nothing to link" {
  rm "${BREW}/opt/gh"

  run ${LINK}

  [ "$status" -eq 1 ]
  [ "$(readlink "${BREW}/bin/gh")" = ../Cellar/gh/1.0/bin/gh ]
}
