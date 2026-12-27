# Dotfiles

## Purpose

This repository contains personal dotfiles managed by chezmoi. The source of
truth is this repository; chezmoi applies source-state files from this repo into
`$HOME`. Most installed files are real files. Legacy symlinks are kept only when
they preserve existing behavior.

The repo covers shell startup files, Git, tmux, legacy Vim/Janus configuration,
Neovim/Lazy.nvim configuration, Ruby defaults, ctags, and mise/asdf-related
tooling.

## Prerequisites

Required for installation:

- `git`
- `bash`
- `chezmoi`
- network access to GitHub for submodules and Neovim plugins

Expected by commonly used configs:

- `zsh`
- `tmux`
- `nvim`
- `git-delta` for the configured Git pager
- `gpg`, `gpgconf`, and `gpg-connect-agent` for signing helpers
- `xclip` for clipboard aliases and tmux copy-mode integration
- `jq`, `curl`, `wget`, and `gh` for shell helper functions
- `envs` and `skate` for managed shell-variable loading
- `ruby`, `bundle`, `rubocop`, and `rspec` for Ruby helpers
- `node` 22 or newer for Copilot Neovim support
- `make` for native Neovim plugin builds where applicable

Optional or host-specific:

- Antigen at `ANTIGEN_PATH` or `/usr/share/zsh-antigen/antigen.zsh`
- Linuxbrew at `/home/linuxbrew/.linuxbrew`
- Snap at `/snap/bin`
- Yandex Cloud shell include at `$HOME/yandex-cloud/path.bash.inc`
- TPM at `$HOME/.tmux/plugins/tpm/tpm`
- `$HOME/.shell.local` for host-local PATH, aliases, and secrets
- `$HOME/.bash_env` and `$HOME/.bash_keys` for local environment/secrets
- `$HOME/.config/.chatgpt.key` for `ChatGPT.nvim`
- `$HOME/.gitconfig.local` for host-specific Git settings, such as the signing
  key or `commit.gpgsign = false` on a host without one

## Installation

On an existing checkout, preview and apply chezmoi:

```bash
./install --dry-run
./install
```

On a new machine:

```bash
chezmoi init git@github.com:vladalive/dotfiles.git
chezmoi diff
chezmoi apply
```

Use `chezmoi diff` to inspect live drift. Use `chezmoi add <target>` or
`chezmoi re-add` only after deciding the live change belongs in git.

## Layout

- `.chezmoiignore` - excludes repo docs, legacy dotbot layout, and vendored code from chezmoi target state
- `dot_*` - source-state files applied into `$HOME`
- `private_dot_config/` - source-state files applied into `$HOME/.config`
- `private_dot_config/git/config.d/` - the Git configuration, one file per theme; `dot_gitconfig` holds identity and the include list and nothing else
- `private_dot_config/git/bin/` - the Git helper scripts the aliases call; sh for thin wrappers, Ruby for anything that deletes
- `private_dot_gnupg/private_gpg-agent.conf` - the only file managed in `~/.gnupg` (never keys): a one-year passphrase cache, so unattended agents can still sign commits a day after the key was unlocked. A running gpg-agent reads it only on reload, and a reload flushes every cached passphrase, so no `run_onchange_` script may reload it; the next agent start picks it up
- `dot_local/bin/executable_gpg-sign-retry` - git's `gpg.program` (`10-auth.gitconfig`, found on PATH because git does not expand `~` there): signs through gpg, and when the cache is empty runs `gpg-preset-signing` and signs once more, so a commit in the window after a gpg-agent restart no longer dies with `cannot open '/dev/tty'`. `gpg-preset-signing.timer` runs every 5 minutes for the same reason. A gpg-agent started by an Omnigent session lives in `omnigent-host.service`'s cgroup and is SIGKILLed when that unit restarts (agents-backlog#1619); the timer starts the agent in a separate transient user service so it survives the oneshot; the timer service retains control-group cleanup for timed-out helpers
- `dot_local/bin/executable_gpg` - PATH shim for the plain `gpg --clearsign` stdin command without a controlling terminal. It uses the same signing retry and forwards other invocations to the next `gpg` in PATH
- `dot_local/bin/executable_gh` - PATH shim that points `GH_CONFIG_DIR` at the real login for harnesses that replace `XDG_CONFIG_HOME`, then runs the next `gh` in PATH. While `~/.local/state/gh-calls/` exists it also appends one line per call (UTC time, pid, ancestor process names, cwd, subcommand words or `api <endpoint>`, the endpoint found past `--hostname` and other flags and marked ` +paginate` when one call fetches every page - never flag values) to `<UTC date>.tsv`, the temporary journal for finding who spends the account's GitHub secondary rate limit (agents-backlog#1746). Remove the directory to switch it off. It also guards the account's 5000/hour REST quota (agents-backlog#2054): `gh auth status` (two REST requests per call) is served from a private cache in `~/.cache/gh-wrapper/` for 10 minutes or until `hosts.yml` changes; before a call that spends quota it reads the bucket's remainder (shared snapshot, every 30 s, both reads free): core from `gh api rate_limit`, graphql from the `X-RateLimit-*` headers of a `{rateLimit{remaining}}` query, because `rate_limit` has under-reported GraphQL use since 2026-12-09 and keeps the last 1500 requests for interactive callers - Omnigent's host process is refused with GitHub's own `API rate limit exceeded` wording, callers under dagu/cron or with `GH_QUOTA_CLASS=background` sleep until the reset, everyone sleeps below 50. Waits and refusals go to `~/.local/state/gh-calls/waits-<UTC date>.log`. Tunables `GH_QUOTA_RESERVE`, `GH_QUOTA_FLOOR`, `GH_QUOTA_REFRESH`, `GH_QUOTA_MAX_WAIT`, `GH_AUTH_STATUS_TTL`; `GH_QUOTA_OFF=1` turns both off
- `dot_local/bin/executable_gh-wrapper-link` - points Homebrew's `bin/gh` at the wrapper, so systemd services whose PATH puts Homebrew before `~/.local/bin` still go through it (the wrapper then runs Homebrew's `opt/gh/bin/gh`); `--check` reports a missing link. `brew upgrade gh` restores the original link, so host-upkeep runs it after every brew upgrade
- `dot_local/bin/executable_gh-calls-report` - Ruby reader of that journal: busiest minutes with their top callers, and totals by caller, command and directory; `--date`, `--from`/`--to` (UTC), `--top`
- `spec/` - RSpec coverage for the Ruby helpers, chezmoi-ignored
- `test/bats/` - Bats coverage for the sh helpers, chezmoi-ignored
- `bin/` - this repo's own tooling (`check`, `lint-shell`, `fmt-shell`, `test-bats`), chezmoi-ignored
- `symlink_dot_dotfiles.tmpl` - keeps `~/.dotfiles` pointing at the chezmoi source repo
- `symlink_dot_janus.tmpl` - preserves the legacy Janus plugin symlink
- `files/janus/` - legacy Vim/Janus plugins retained for `~/.janus`
- `install` - wrapper around `chezmoi --source <repo> --force apply`

## Usage

Keep machine-specific configuration out of this repository. Use
`$HOME/.shell.local` for local aliases, PATH additions, and host-specific
overrides. Use local secret files such as `$HOME/.bash_keys`,
`$HOME/.bash_env`, and `$HOME/.config/.chatgpt.key`; do not commit secrets.

Shell config is intentionally shared where practical. `zshrc`, `bashrc`, and
`bash_profile` may all source local files, so guard additions against duplicate
loading when needed.

`dot_zshenv` puts asdf, Linuxbrew and, where installed, the Google Cloud SDK
on PATH for every zsh, then runs the `envs` loader. Stored environment values
remain in the local Skate `@env` database and must not be added to this repo.

## Development

Prefer changing chezmoi source-state files such as `dot_zshenv`, `dot_zshrc`,
`dot_gitconfig`, and `private_dot_config/nvim/init.lua`.

For Git changes:

- settings go in the matching `private_dot_config/git/config.d/` fragment, not
  in `dot_gitconfig`; touch `dot_gitconfig` only to add a fragment to the
  include list, which git cannot glob
- an alias with a shell body goes in `private_dot_config/git/bin/` as a script,
  and the alias becomes `"!~/.config/git/bin/git-<name>"`. Bodies stopped
  living in the config because git's own quoting had silently corrupted
  several of them
- a helper that deletes branches, worktrees or file contents is written in Ruby
  and gets a spec; a thin wrapper around one git command stays in POSIX sh
- every helper is covered either way: sh by Bats in `test/bats/`, Ruby by RSpec
  in `spec/`. `bin/lint-shell` and `bin/fmt-shell` cover the sh ones' style,
  and a new script under `bin/` or `private_dot_config/git/bin/` is picked up
  by both automatically

Do not edit dependency or vendored code under `files/janus/` unless the task is
explicitly to update that dependency. For legacy Vim plugins, prefer submodule
updates over direct source edits.

For Neovim changes:

- edit `private_dot_config/nvim/init.lua`, `private_dot_config/nvim/nvim_core/`, or `private_dot_config/nvim/lua/custom/my/`
- keep plugin configuration in focused files under `private_dot_config/nvim/lua/custom/my/`
- do not run `Lazy sync` as a verification step unless updating plugins is
  intentional
- treat `lazy-lock.json` changes as plugin updates, not incidental config edits

Keep commits small and coherent. Do not leave completed work uncommitted.

## Testing

`bin/check` runs everything CI runs, in the same order:

```bash
bin/check
```

It needs `shellcheck`, `shfmt` (both pinned in `mise.toml`), `bats`
(`brew install bats-core`) and `bundle`. CI runs the same three suites on
every push to master and every pull request; see `.github/workflows/ci.yml`.

For a single area, run the piece directly:

```bash
bin/lint-shell           # ShellCheck over the sh helpers and bin/
bin/fmt-shell --check    # shfmt -i 2 -ci, diff only
bin/fmt-shell            # ...and rewrite
bin/test-bats            # Bats, the sh Git helpers
bundle exec rspec        # RSpec, the Ruby Git helpers
```

Both suites drive a real git repository in a temp directory with `$HOME`
redirected there, so neither can read the real `~/.gitconfig` - which signs
commits, sets `merge.ff` and defines the aliases under test.

The rest of the repository is checked by hand.

Shell startup files:

```bash
zsh -n dot_zshenv dot_zshrc
bash -n dot_bashrc dot_bash_profile dot_bash_aliases
```

Git config - the root file, then each fragment on its own:

```bash
git config --file dot_gitconfig --list >/dev/null
for f in private_dot_config/git/config.d/*.gitconfig; do
  git config --file "$f" --list >/dev/null || echo "broken: $f"
done
```

Check the fragments individually. `--includes` on `dot_gitconfig` follows the
paths into `$HOME`, so it validates what chezmoi applied last time rather than
what is in the working tree. Conversely, comparing effective config before and
after a change does need `--includes`: it defaults to off whenever the file is
named explicitly, and without it a split looks like it deleted every setting.

Submodules:

```bash
git submodule status --recursive
```

tmux:

```bash
tmux -L dotfiles-test -f dot_tmux.conf start-server \; \
  source-file dot_tmux.conf \; \
  kill-server
```

Neovim, for a specific Lazy plugin:

```bash
nvim --headless -u private_dot_config/nvim/init.lua \
  '+lua require("lazy").load({ plugins = { "PLUGIN_NAME" } }); vim.wait(1000)' \
  '+qa'
```

Neovim, for core startup:

```bash
nvim --headless -u private_dot_config/nvim/init.lua '+qa'
```

Formatting/linting tools such as `stylua`, `selene`, `shellcheck`, and
`rubocop` are useful when installed, but not every machine has all of them.
Prefer targeted checks that match the files changed.
