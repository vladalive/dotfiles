#!/usr/bin/env bats

load helper

teardown() {
  if [ -n "${TEST_GNUPGHOME:-}" ]; then
    gpgconf --kill gpg-agent
    rm -rf "${TEST_GNUPGHOME}"
  fi
  if [ -n "${SANDBOX:-}" ]; then
    teardown_sandbox
  fi
}

# `command -v gpg` returns the dotfiles shim in an agent shell where
# ~/.local/bin is first on PATH; pick the real binary from PATH without it.
find_real_gpg() {
  local directory old_ifs="${IFS}"
  IFS=:
  for directory in ${PATH}; do
    case "${directory}" in
      "${HOME}/.local/bin" | "${HOME}/.local/bin/") continue ;;
    esac
    if [ -x "${directory:-.}/gpg" ] && [ ! -d "${directory:-.}/gpg" ]; then
      IFS="${old_ifs}"
      printf '%s\n' "${directory:-.}/gpg"
      return 0
    fi
  done
  IFS="${old_ifs}"
  return 1
}

path_without() {
  local unwanted="${1%/}" directory cleaned="" old_ifs="${IFS}"
  IFS=:
  for directory in ${PATH}; do
    [ "${directory%/}" = "${unwanted}" ] && continue
    cleaned="${cleaned:+${cleaned}:}${directory}"
  done
  IFS="${old_ifs}"
  printf '%s\n' "${cleaned}"
}

@test "plain gpg --clearsign retries with a cold agent and no controlling terminal" {
  real_home="${HOME}"
  real_gpg="$(find_real_gpg)" || skip 'requires gpg'
  command -v gpgconf >/dev/null || skip 'requires gpgconf'
  command -v setsid >/dev/null || skip 'requires setsid'
  # Keep shim managers from rebuilding PATH inside the preset helper.
  real_ruby="$(ruby -rrbconfig -e 'puts RbConfig.ruby')"
  setup_sandbox
  TEST_GNUPGHOME="$(mktemp -d /tmp/gpg-test.XXXXXX)"
  export GNUPGHOME="${TEST_GNUPGHOME}"
  unset GPG_PRESET_SIGNING GPG_SIGN_RETRY_PROGRAM GPG_AGENT_INFO GPG_TTY BWS_ACCESS_TOKEN
  printf 'allow-preset-passphrase\npinentry-program %s/missing-pinentry\n' "${GNUPGHOME}" >"${GNUPGHOME}/gpg-agent.conf"

  uid='Test signing <gpg-clear-sign@example.test>'
  # This passphrase belongs to the throwaway key only.
  printf 'test passphrase\n' | "${real_gpg}" --batch --pinentry-mode loopback --passphrase-fd 0 \
    --quick-generate-key "${uid}" ed25519 sign 0
  keyid="$("${real_gpg}" --with-colons --list-secret-keys "${uid}" | awk -F: '$1 == "sec" { print $5 }')"
  [ -n "${keyid}" ]
  git config --global user.signingkey "${keyid}"

  mkdir -p "${HOME}/.local/bin" "${HOME}/.config/git/bin"
  ln -s "${real_ruby}" "${HOME}/.local/bin/ruby"
  install -m 755 "${BATS_TEST_DIRNAME}/../../dot_local/bin/executable_gpg" "${HOME}/.local/bin/gpg"
  install -m 755 "${BATS_TEST_DIRNAME}/../../dot_local/bin/executable_gpg-sign-retry" "${HOME}/.local/bin/gpg-sign-retry"
  install -m 755 "${SCRIPT_DIR}/executable_gpg-preset-signing" "${HOME}/.config/git/bin/gpg-preset-signing"
  stub_command envs '
    [ "$1 $2 $3 $4 $5 $6" = "exec BWS_ACCESS_TOKEN -- bws-envs secret get" ] || exit 1
    echo "test passphrase"
    echo preset >>"${GNUPGHOME}/calls"'
  export PATH="${HOME}/.local/bin:$(path_without "${real_home}/.local/bin")"

  gpgconf --kill gpg-agent
  run setsid --wait sh -c 'printf "test\n" | "$1" --clearsign' sh "${real_gpg}"
  [ "$status" -ne 0 ]
  [ ! -e "${GNUPGHOME}/calls" ]

  gpgconf --kill gpg-agent
  run setsid --wait sh -c 'printf "test\n" | gpg --clearsign > "$1"' sh "${SANDBOX}/signed.asc"
  [ "$status" -eq 0 ]
  [ "$(cat "${GNUPGHOME}/calls")" = preset ]
  gpg --verify "${SANDBOX}/signed.asc"
}
