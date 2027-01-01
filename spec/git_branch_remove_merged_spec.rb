# frozen_string_literal: true

RSpec.describe 'git branch-remove-merged' do
  let(:repo) { create_repo }

  # No real gh by default: the examples below that care about squash merges hand
  # the script a stand-in, and the rest must not depend on a GitHub login.
  def released_log = File.join(sandbox, 'released-worktrees.jsonl')

  # A workspaces command that says no session holds any worktree unless a test
  # hands its own: no real omnigent-dispatch in specs.
  def fake_workspaces(output = '{"paths":[]}', status: 0)
    path = File.join(sandbox, "fake-workspaces-#{status}-#{output.hash.abs}")
    File.write(path, "#!/bin/sh\nif [ #{status} -ne 0 ]; then exit #{status}; fi\ncat <<'JSON'\n#{output}\nJSON\n")
    File.chmod(0o755, path)
    path
  end

  def run(*args, env: {})
    defaults = { 'BRANCH_REMOVE_MERGED_GH' => 'false',
                 'BRANCH_REMOVE_MERGED_WORKSPACES' => fake_workspaces,
                 'HOST_UPKEEP_RELEASED_WORKTREES' => released_log }
    run_script('git-branch-remove-merged', *args, chdir: repo, env: defaults.merge(env))
  end

  # A gh that answers `pr list` with the given merged PRs.
  def fake_gh(prs)
    path = File.join(sandbox, 'fake-gh')
    File.write(path, "#!/bin/sh\ncat <<'JSON'\n#{JSON.generate(prs)}\nJSON\n")
    File.chmod(0o755, path)
    path
  end

  def branch_created(name, days:)
    git!(repo, 'branch', name, env: { 'GIT_COMMITTER_DATE' => days_ago(days) })
  end

  # Merge a branch the way a squash-merge PR does: its commits never become
  # ancestors of master, so `--merged` cannot see it.
  def squash_merged_branch(name)
    git!(repo, 'checkout', '-q', '-b', name)
    write_commit(repo, "#{name}.txt", "#{name}\n", "work on #{name}")
    tip = git!(repo, 'rev-parse', name).strip
    git!(repo, 'checkout', '-q', 'master')
    git!(repo, 'merge', '--squash', '-q', name)
    git!(repo, 'commit', '-q', '-m', "squash #{name}")
    tip
  end

  def add_worktree(name, branch)
    path = File.join(sandbox, name)
    git!(repo, 'worktree', 'add', '-q', path, branch)
    File.realpath(path)
  end

  def create_reftable_repo
    path = File.join(sandbox, 'reftable')
    FileUtils.mkdir_p(path)
    git!(path, 'init', '-q', '-b', 'master', '--ref-format=reftable')
    git!(path, 'config', 'user.name', 'Test Author')
    git!(path, 'config', 'user.email', 'author@example.test')
    git!(path, 'config', 'commit.gpgsign', 'false')
    write_commit(path, 'README.md', "hello\n", 'initial commit')
    path
  end

  it 'removes a merged branch that has commits of its own' do
    merged_branch(repo, 'feature')

    stdout, _stderr, status = run

    expect(status).to be_success
    expect(stdout).to include('Removed feature')
    expect(stdout).to include('Removed 1 merged branch and 0 worktrees.')
    expect(local_branches(repo)).not_to include('feature')
  end

  it 'does not leave upstream configuration for a recreated branch' do
    merged_branch(repo, 'feature')
    git!(repo, 'config', 'branch.feature.remote', 'origin')
    git!(repo, 'config', 'branch.feature.merge', 'refs/heads/master')
    _stdout, stderr, status = run
    expect(status).to be_success, stderr
    git!(repo, 'branch', 'feature')
    expect(git!(repo, 'config', '--local', '--list')).not_to include('branch.feature.')
  end

  it 'keeps every candidate retryable when the Git config lock is held' do
    %w[aaa zzz].each do |branch|
      merged_branch(repo, branch)
      git!(repo, 'config', "branch.#{branch}.remote", 'origin')
    end
    lock = File.join(repo, '.git', 'config.lock')
    File.write(lock, 'held by another process')

    stdout, _stderr, status = run
    expect(status).not_to be_success
    expect(stdout).to include('Skipping aaa:', 'Skipping zzz:')
    expect(local_branches(repo)).to include('aaa', 'zzz')
    expect(File.read(lock)).to eq('held by another process')
    expect(git!(repo, 'config', '--local', '--list')).to include('branch.aaa.remote', 'branch.zzz.remote')

    File.unlink(lock)
    _stdout, stderr, status = run
    expect(status).to be_success, stderr
    expect(local_branches(repo)).not_to include('aaa', 'zzz')
    expect(git!(repo, 'config', '--local', '--list')).not_to include('branch.aaa.', 'branch.zzz.')
  end

  it 'keeps the branch and releases the config lock if the ref update fails' do
    merged_branch(repo, 'feature')
    git!(repo, 'config', 'branch.feature.remote', 'origin')
    bin = File.join(sandbox, 'git-wrapper')
    FileUtils.mkdir_p(bin)
    real_git = `which git`.strip
    wrapper = File.join(bin, 'git')
    File.write(wrapper, "#!/bin/sh\n[ \"$1\" = update-ref ] && exit 1\nexec #{real_git} \"$@\"\n")
    File.chmod(0o755, wrapper)

    _stdout, stderr, status = run(env: { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}" })

    expect(status).not_to be_success
    expect(stderr).to include('Could not remove feature')
    expect(local_branches(repo)).to include('feature')
    expect(git!(repo, 'config', '--local', '--list')).to include('branch.feature.remote')
    expect(File).not_to exist(File.join(repo, '.git', 'config.lock'))
  end

  it 'counts a worktree removed before a busy config lock prevents branch removal' do
    merged_branch(repo, 'feature')
    worktree = add_worktree('feature-wt', 'feature')
    lock = File.join(repo, '.git', 'config.lock')
    File.write(lock, 'held')

    stdout, _stderr, status = run
    expect(status).not_to be_success
    expect(stdout).to include("Removed worktree #{worktree}", 'Removed 0 merged branches and 1 worktree.')
    expect(Dir).not_to exist(worktree)
    expect(local_branches(repo)).to include('feature')
    expect(File.read(lock)).to eq('held')
  end

  it 'drops the branch config when another process deleted the ref first' do
    %w[aaa zzz].each do |branch|
      merged_branch(repo, branch)
      git!(repo, 'config', "branch.#{branch}.remote", 'origin')
      git!(repo, 'config', "branch.#{branch}.merge", 'refs/heads/master')
    end
    bin = File.join(sandbox, 'git-wrapper')
    FileUtils.mkdir_p(bin)
    real_git = `which git`.strip
    wrapper = File.join(bin, 'git')
    File.write(wrapper, "#!/bin/sh\nif [ \"$1\" = update-ref ] && [ \"$3\" = refs/heads/aaa ]; then\n  #{real_git} update-ref -d refs/heads/aaa\n  exit 1\nfi\nexec #{real_git} \"$@\"\n")
    File.chmod(0o755, wrapper)

    stdout, stderr, status = run(env: { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}" })
    expect(status).to be_success, stderr
    expect(stdout).to include('Removed aaa', 'Removed zzz')
    expect(stdout).not_to include('retry')
    expect(stderr).not_to include('Could not remove aaa')
    expect(local_branches(repo)).not_to include('aaa', 'zzz')
    expect(git!(repo, 'config', '--local', '--list')).not_to include('branch.aaa.', 'branch.zzz.')
    expect(File).not_to exist(File.join(repo, '.git', 'config.lock'))
  end

  it 'retains the prepared lock when the failed ref update cannot be verified' do
    merged_branch(repo, 'feature')
    git!(repo, 'config', 'branch.feature.remote', 'origin')
    bin = File.join(sandbox, 'git-wrapper')
    FileUtils.mkdir_p(bin)
    real_git = `which git`.strip
    marker = File.join(sandbox, 'attempted')
    wrapper = File.join(bin, 'git')
    File.write(wrapper, "#!/bin/sh\nif [ \"$1\" = update-ref ]; then touch #{marker}; exit 1; fi\nif [ -f #{marker} ] && [ \"$1\" = rev-parse ]; then exit 2; fi\nexec #{real_git} \"$@\"\n")
    File.chmod(0o755, wrapper)

    _stdout, stderr, status = run(env: { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}" })
    expect(status).not_to be_success
    expect(stderr).to include('may have completed', 'prepared config remains')
    expect(File).to exist(File.join(repo, '.git', 'config.lock'))
    expect(local_branches(repo)).to include('feature')
  end

  it 'preserves config permissions under a restrictive umask' do
    merged_branch(repo, 'feature')
    git!(repo, 'config', 'branch.feature.remote', 'origin')
    config = File.join(repo, '.git', 'config')
    File.chmod(0o664, config)
    old_umask = File.umask(0o077)
    begin
      _stdout, stderr, status = run
      expect(status).to be_success, stderr
      expect(File.stat(config).mode & 0o777).to eq(0o664)
    ensure
      File.umask(old_umask)
    end
  end

  def run_interrupted_during_update_ref(signal)
    merged_branch(repo, 'feature')
    bin = File.join(sandbox, 'git-wrapper')
    FileUtils.mkdir_p(bin)
    real_git = `which git`.strip
    wrapper = File.join(bin, 'git')
    File.write(wrapper, "#!/bin/sh\nif [ \"$1\" = update-ref ]; then kill -#{signal} $PPID; sleep 1; exit 1; fi\nexec #{real_git} \"$@\"\n")
    File.chmod(0o755, wrapper)

    run(env: { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}" })
  end

  it 'reports the retained lock on interruption during update-ref' do
    _stdout, stderr, status = run_interrupted_during_update_ref('INT')
    expect(status.exitstatus).to eq(130)
    expect(stderr).to include('Interrupted', 'inspect the ref and prepared config')
    expect(stderr).not_to match(/^\s+from /)
    expect(File).to exist(File.join(repo, '.git', 'config.lock'))
    expect(local_branches(repo)).to include('feature')
  end

  it 'reports the retained lock on termination during update-ref' do
    _stdout, stderr, status = run_interrupted_during_update_ref('TERM')
    expect(status.exitstatus).to eq(143)
    expect(stderr).to include('Interrupted', 'inspect the ref and prepared config')
    expect(stderr).not_to match(/^\s+from /)
    expect(File).to exist(File.join(repo, '.git', 'config.lock'))
    expect(local_branches(repo)).to include('feature')
  end

  it 'reports the retained lock on hangup during update-ref' do
    _stdout, stderr, status = run_interrupted_during_update_ref('HUP')
    expect(status.exitstatus).to eq(129)
    expect(stderr).to include('Interrupted', 'inspect the ref and prepared config')
    expect(stderr).not_to match(/^\s+from /)
    expect(File).to exist(File.join(repo, '.git', 'config.lock'))
    expect(local_branches(repo)).to include('feature')
  end

  it 'never touches a protected branch' do
    merged_branch(repo, 'develop')

    stdout, _stderr, = run

    expect(stdout).to include('No merged branches to remove.')
    expect(local_branches(repo)).to include('develop')
  end

  it 'never touches the branch that is checked out' do
    merged_branch(repo, 'feature')
    git!(repo, 'checkout', '-q', 'feature')

    stdout, _stderr, = run

    expect(stdout).to include('No merged branches to remove.')
    expect(local_branches(repo)).to include('feature')
  end

  # The failure that made this guard necessary: a branch created and claimed but
  # not yet committed to is an ancestor of master by definition, so "merged"
  # calls it disposable when it is the opposite.
  it 'skips a branch that has no commits of its own yet' do
    git!(repo, 'branch', 'claimed')

    stdout, _stderr, = run

    expect(stdout).to include('Skipping claimed: no commits of its own yet')
    expect(stdout).to include('Skipped 1 merged branch')
    expect(local_branches(repo)).to include('claimed')
  end

  it 'removes the worktree along with the branch' do
    merged_branch(repo, 'feature')
    worktree = add_worktree('feature-wt', 'feature')

    stdout, _stderr, = run

    expect(stdout).to include('Removed feature (and 1 worktree)')
    expect(local_branches(repo)).not_to include('feature')
    expect(Dir.exist?(worktree)).to be false
  end

  it 'removes a branch whose worktree path is not ASCII under LC_ALL=C' do
    merged_branch(repo, 'feature')
    worktree = File.join(sandbox, 'кириллица', 'feature-wt')
    FileUtils.mkdir_p(File.dirname(worktree))
    git!(repo, 'worktree', 'add', '-q', worktree, 'feature')

    stdout, stderr, status = run(env: { 'LC_ALL' => 'C' })

    expect(status).to be_success, stderr
    expect(stdout).to include('Removed feature (and 1 worktree)')
    expect(local_branches(repo)).not_to include('feature')
    expect(Dir.exist?(worktree)).to be false
  end

  it 'skips a branch whose worktree has uncommitted work' do
    merged_branch(repo, 'feature')
    worktree = add_worktree('feature-wt', 'feature')
    File.write(File.join(worktree, 'scratch.txt'), "in progress\n")

    stdout, _stderr, = run

    expect(stdout).to include('Skipping feature: worktree has modified or untracked files')
    expect(local_branches(repo)).to include('feature')
    expect(Dir.exist?(worktree)).to be true
  end

  # The other half of the same failure: a worktree an agent opened a minute ago
  # is clean, and looks exactly like an abandoned one.
  it 'skips a branch whose clean worktree a live process is sitting in' do
    merged_branch(repo, 'feature')
    worktree = add_worktree('feature-wt', 'feature')

    stdout = with_process_in(worktree) { run.first }

    expect(stdout).to include('Skipping feature: a live process has its cwd inside the worktree')
    expect(local_branches(repo)).to include('feature')
    expect(Dir.exist?(worktree)).to be true
  end

  it 'reports without deleting under --dry-run' do
    merged_branch(repo, 'feature')
    worktree = add_worktree('feature-wt', 'feature')

    stdout, _stderr, status = run('--dry-run')

    expect(status).to be_success
    expect(stdout).to include('Would remove feature (and 1 worktree)')
    expect(stdout).to include('Would remove 1 merged branch and 1 worktree.')
    expect(local_branches(repo)).to include('feature')
    expect(Dir.exist?(worktree)).to be true
  end

  describe 'worktrees held by omnigent sessions' do
    it 'keeps the worktree and branch if the release record cannot be written' do
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      blocked = File.join(sandbox, 'not-a-directory')
      File.write(blocked, 'file')

      stdout, stderr, status = run(env: { 'HOST_UPKEEP_RELEASED_WORKTREES' => File.join(blocked, 'released.jsonl') })

      expect(status.success? && !stdout.include?('Skipping')).to be(false), stderr
      expect(Dir.exist?(worktree)).to be true
      expect(local_branches(repo)).to include('feature')
    end

    it 'keeps a branch advanced while merged pull requests are listed' do
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      gh = File.join(sandbox, 'committing-gh')
      File.write(gh, <<~SH)
        #!/bin/sh
        echo new > "#{worktree}/new.txt"
        git -C "#{worktree}" add new.txt
        git -C "#{worktree}" commit -q -m new
        echo '[]'
      SH
      File.chmod(0o755, gh)
      stdout, stderr, status = run(env: { 'BRANCH_REMOVE_MERGED_GH' => gh })
      expect(status).to be_success, stderr
      expect(Dir.exist?(worktree)).to be true
      expect(local_branches(repo)).to include('feature')
      expect(git!(worktree, 'log', '-1', '--format=%s').strip).to eq('new')
      expect(stdout).to include('Skipping feature: branch tip changed')
    end

    it 'keeps a worktree and branch when the branch advances during the final dispatcher call' do
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      calls = File.join(sandbox, 'dispatcher-called')
      dispatcher = File.join(sandbox, 'committing-workspaces')
      File.write(dispatcher, <<~SH)
        #!/bin/sh
        if [ -f "#{calls}" ]; then
          echo new > "#{worktree}/new.txt"
          git -C "#{worktree}" add new.txt
          git -C "#{worktree}" commit -q -m new
        fi
        touch "#{calls}"
        echo '{"paths":[]}'
      SH
      File.chmod(0o755, dispatcher)

      stdout, stderr, status = run(env: { 'BRANCH_REMOVE_MERGED_WORKSPACES' => dispatcher })

      expect(status).to be_success, stderr
      expect(Dir.exist?(worktree)).to be true
      expect(local_branches(repo)).to include('feature')
      expect(git!(worktree, 'log', '-1', '--format=%s').strip).to eq('new')
      expect(stdout).to include('Skipping feature: branch tip changed')
    end

    it 'keeps a branch whose worktree is stopped in an interactive rebase' do
      git!(repo, 'checkout', '-q', '-b', 'feature')
      write_commit(repo, 'a.txt', "a\n", 'first')
      write_commit(repo, 'b.txt', "b\n", 'second')
      git!(repo, 'checkout', '-q', 'master')
      git!(repo, 'merge', '-q', '--no-ff', '-m', 'merge feature', 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      git!(worktree, 'rebase', '-i', 'HEAD~2', env: { 'GIT_SEQUENCE_EDITOR' => "sed -i '1s/^pick/edit/'" })
      expect(git!(worktree, 'branch', '--show-current').strip).to eq('')

      stdout, stderr, status = run

      expect(status).to be_success, stderr
      expect(Dir.exist?(worktree)).to be true
      expect(local_branches(repo)).to include('feature')
      expect(stdout).to include('Skipping feature: branch is checked out or in the middle of an operation')
    end

    it 'removes an unrelated merged branch while another worktree is stopped in a conflicting rebase' do
      merged_branch(repo, 'done-work')
      write_commit(repo, 'conflict.txt', "base\n", 'base')
      git!(repo, 'checkout', '-q', '-b', 'other')
      write_commit(repo, 'conflict.txt', "other\n", 'other change')
      git!(repo, 'checkout', '-q', 'master')
      write_commit(repo, 'conflict.txt', "master\n", 'master change')
      worktree = add_worktree('other-wt', 'other')
      _output, _errors, rebase = Open3.capture3(git_env, 'git', 'rebase', 'master', chdir: worktree)
      expect(rebase).not_to be_success
      gitdir = git!(worktree, 'rev-parse', '--absolute-git-dir').strip
      expect(File.exist?(File.join(gitdir, 'REBASE_HEAD'))).to be true

      stdout, stderr, status = run
      expect(status).to be_success, stderr
      expect(stdout).to include('Removed done-work')
      expect(local_branches(repo)).not_to include('done-work')
      expect(local_branches(repo)).to include('other')
      expect(Dir.exist?(worktree)).to be true
    end

    it 'removes an unrelated merged branch when another worktree uses relative git paths' do
      merged_branch(repo, 'done-work')
      git!(repo, 'branch', 'other')
      worktree = File.join(sandbox, 'relative-wt')
      git!(repo, 'worktree', 'add', '--relative-paths', '-q', worktree, 'other')
      gitdir = git!(worktree, 'rev-parse', '--absolute-git-dir').strip
      expect(File.read(File.join(gitdir, 'gitdir')).strip).not_to start_with('/')

      stdout, stderr, status = run
      expect(status).to be_success, stderr
      expect(stdout).to include('Removed done-work')
      expect(local_branches(repo)).not_to include('done-work')
      expect(Dir.exist?(worktree)).to be true
    end

    it 'keeps the stopped branch and update-refs branches when its worktree is inaccessible' do
      git!(repo, 'checkout', '-q', '-b', 'feature')
      write_commit(repo, 'a.txt', "a\n", 'first')
      branch_created('intermediate', days: 3)
      write_commit(repo, 'b.txt', "b\n", 'second')
      git!(repo, 'checkout', '-q', 'master')
      git!(repo, 'merge', '-q', '--no-ff', '-m', 'merge feature', 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      git!(worktree, 'rebase', '-i', '--update-refs', 'HEAD~2', env: { 'GIT_SEQUENCE_EDITOR' => "sed -i '1s/^pick/edit/'" })
      gitdir = git!(worktree, 'rev-parse', '--absolute-git-dir').strip
      expect(File.read(File.join(gitdir, 'rebase-merge', 'update-refs'))).to include('refs/heads/intermediate')
      File.rename(worktree, "#{worktree}-unavailable")

      stdout, stderr, status = run
      expect(status).to be_success, stderr
      expect(local_branches(repo)).to include('feature', 'intermediate')
      expect(stdout).to include('Skipping feature: branch is checked out or in the middle of an operation',
                                'Skipping intermediate: branch is checked out or in the middle of an operation')
    end

    it 'skips a missing worktree and still removes another merged branch' do
      merged_branch(repo, 'aaa-feature')
      worktree = add_worktree('aaa-feature-wt', 'aaa-feature')
      moved = "#{worktree}-moved"
      File.rename(worktree, moved)
      merged_branch(repo, 'zzz-done')

      stdout, stderr, status = run

      expect(status).to be_success, stderr
      expect(stdout).to include('Skipping aaa-feature: worktree directory is missing or inaccessible')
      expect(stdout).to include(worktree)
      expect(local_branches(repo)).to include('aaa-feature')
      expect(local_branches(repo)).not_to include('zzz-done')
      expect(Dir.exist?(moved)).to be true
    end

    it 'keeps a worktree detached at the same commit during the final check' do
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      calls = File.join(sandbox, 'dispatcher-called')
      dispatcher = File.join(sandbox, 'detaching-workspaces')
      File.write(dispatcher, "#!/bin/sh\nif [ -f \"#{calls}\" ]; then git -C \"#{worktree}\" checkout -q --detach; fi\ntouch \"#{calls}\"\necho '{\"paths\":[]}'\n")
      File.chmod(0o755, dispatcher)

      stdout, stderr, status = run(env: { 'BRANCH_REMOVE_MERGED_WORKSPACES' => dispatcher })
      expect(status).to be_success, stderr
      expect(stdout).to include('Skipping feature: worktree changed during cleanup')
      expect(Dir.exist?(worktree)).to be true
      expect(local_branches(repo)).to include('feature')
      expect(File.exist?(released_log)).to be false
    end

    it 'keeps a worktree that the dispatcher detached and committed in during the final call' do
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      calls = File.join(sandbox, 'dispatcher-called')
      dispatcher = File.join(sandbox, 'detaching-workspaces')
      # Skips the first two calls (initial check, first in-loop check), acts on
      # the last one before removal.
      File.write(dispatcher, <<~SH)
        #!/bin/sh
        n=$(cat "#{calls}" 2>/dev/null || echo 0)
        n=$((n + 1))
        echo $n > "#{calls}"
        if [ "$n" -ge 2 ]; then
          git -C "#{worktree}" checkout -q --detach
          echo new > "#{worktree}/new.txt"
          git -C "#{worktree}" add new.txt
          git -C "#{worktree}" commit -q -m detached
        fi
        echo '{"paths":[]}'
      SH
      File.chmod(0o755, dispatcher)

      stdout, stderr, status = run(env: { 'BRANCH_REMOVE_MERGED_WORKSPACES' => dispatcher })

      expect(status).to be_success, stderr
      expect(Dir.exist?(worktree)).to be true
      expect(local_branches(repo)).to include('feature')
      expect(git!(worktree, 'log', '-1', '--format=%s').strip).to eq('detached')
      expect(stdout).to include('Skipping feature')
      expect(File.exist?(released_log)).to be false
    end

    it 'keeps ignored state created during the final dispatcher request' do
      write_commit(repo, '.gitignore', "runtime-state.db\n", 'ignore runtime state')
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      calls = File.join(sandbox, 'dispatcher-called')
      dispatcher = File.join(sandbox, 'writing-workspaces')
      File.write(dispatcher, <<~SH)
        #!/bin/sh
        if [ -f "#{calls}" ]; then
          echo state > "#{worktree}/runtime-state.db"
        fi
        touch "#{calls}"
        echo '{"paths":[]}'
      SH
      File.chmod(0o755, dispatcher)

      stdout, stderr, status = run(env: { 'BRANCH_REMOVE_MERGED_WORKSPACES' => dispatcher })

      expect(status).to be_success, stderr
      expect(File.read(File.join(worktree, 'runtime-state.db'))).to eq("state\n")
      expect(local_branches(repo)).to include('feature')
      expect(stdout).to include('worktree holds ignored files')
    end

    it 'records a permanent repository when run from a linked worktree with a separate git directory' do
      git!(repo, 'init', '-q', '--separate-git-dir', File.join(sandbox, 'separate.git'))
      merged_branch(repo, 'feature')
      target = add_worktree('feature-wt', 'feature')
      git!(repo, 'branch', 'runner')
      runner = add_worktree('runner-wt', 'runner')
      env = { 'BRANCH_REMOVE_MERGED_GH' => 'false',
              'BRANCH_REMOVE_MERGED_WORKSPACES' => fake_workspaces,
              'HOST_UPKEEP_RELEASED_WORKTREES' => released_log }

      _stdout, stderr, status = run_script('git-branch-remove-merged', chdir: runner, env: env)

      expect(status).to be_success, stderr
      expect(Dir.exist?(target)).to be false
      entry = JSON.parse(File.readlines(released_log).first)
      git!(repo, 'worktree', 'remove', runner)
      expect(entry.fetch('repo')).to eq(File.realpath(File.join(sandbox, 'separate.git')))
      git!(entry.fetch('repo'), 'worktree', 'add', '--detach', target, entry.fetch('head'))
      expect(git!(target, 'rev-parse', 'HEAD').strip).to eq(entry.fetch('head'))
    end

    it 'refreshes session protection after each worktree removal' do
      merged_branch(repo, 'aaa')
      merged_branch(repo, 'zzz')
      first = add_worktree('aaa-wt', 'aaa')
      second = add_worktree('zzz-wt', 'zzz')
      dispatcher = File.join(sandbox, 'changing-workspaces')
      File.write(dispatcher, "#!/bin/sh\nif [ -d \"#{first}\" ]; then\n  echo '{\"paths\":[]}'\nelse\n  echo '#{JSON.generate('paths' => [second])}'\nfi\n")
      File.chmod(0o755, dispatcher)

      stdout, stderr, status = run(env: { 'BRANCH_REMOVE_MERGED_WORKSPACES' => dispatcher })

      expect(status).to be_success, stderr
      expect(Dir.exist?(first)).to be false
      expect(Dir.exist?(second)).to be true
      expect(local_branches(repo)).to include('zzz')
      expect(stdout).to include('Skipping zzz: worktree belongs to a live omnigent session')
    end

    it 'records a surviving repository when its git directory is separate' do
      git!(repo, 'init', '-q', '--separate-git-dir', File.join(sandbox, 'separate.git'))
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')

      _stdout, stderr, status = run

      expect(status).to be_success, stderr
      expect(Dir.exist?(worktree)).to be false
      entry = JSON.parse(File.readlines(released_log).first)
      expect(entry).to include('path' => worktree, 'repo' => File.realpath(File.join(sandbox, 'separate.git')))
    end

    it 'keeps a merged branch and its worktree while a session holds it' do
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      output = JSON.generate({ 'paths' => [worktree], 'auto_release' => true, 'note' => nil })

      stdout, _stderr, = run(env: { 'BRANCH_REMOVE_MERGED_WORKSPACES' => fake_workspaces(output) })

      expect(stdout).to include('Skipping feature: worktree belongs to a live omnigent session')
      expect(local_branches(repo)).to include('feature')
      expect(Dir.exist?(worktree)).to be true
      expect(File.exist?(released_log)).to be false
    end

    it 'protects the worktree when the session names a directory inside it' do
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      inside = File.join(worktree, 'app')
      FileUtils.mkdir_p(inside)
      output = JSON.generate({ 'paths' => [inside], 'auto_release' => true })

      stdout, _stderr, = run(env: { 'BRANCH_REMOVE_MERGED_WORKSPACES' => fake_workspaces(output) })

      expect(stdout).to include('Skipping feature: worktree belongs to a live omnigent session')
      expect(Dir.exist?(worktree)).to be true
    end

    it 'keeps the worktree when the session list cannot be read' do
      FileUtils.mkdir_p(File.join(sandbox, '.omnigent'))
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')

      stdout, _stderr, = run(env: { 'BRANCH_REMOVE_MERGED_WORKSPACES' => fake_workspaces('', status: 1) })

      expect(stdout).to include('Skipping feature:')
      expect(local_branches(repo)).to include('feature')
      expect(Dir.exist?(worktree)).to be true
    end

    it 'records each removed worktree in released-worktrees.jsonl' do
      merged_branch(repo, 'feature')
      worktree = add_worktree('feature-wt', 'feature')
      head = git!(worktree, 'rev-parse', 'HEAD').strip

      stdout, _stderr, = run

      expect(stdout).to include('Removed feature (and 1 worktree)')
      expect(Dir.exist?(worktree)).to be false
      entries = File.readlines(released_log, chomp: true).map { |line| JSON.parse(line) }
      expect(entries.size).to eq(1)
      expect(entries.first).to include('path' => worktree, 'branch' => 'feature', 'head' => head,
                                       'repo' => File.realpath(repo))
      expect(entries.first['removed_at']).to match(/\A\d{4}-\d{2}-\d{2}T/)
    end

    it 'does not record removals under --dry-run' do
      merged_branch(repo, 'feature')
      add_worktree('feature-wt', 'feature')

      run('--dry-run')

      expect(File.exist?(released_log)).to be false
    end
  end

  describe 'a branch with no commits of its own' do
    it 'is removed with its clean worktree once it is older than 48 hours' do
      branch_created('abandoned', days: 3)
      worktree = add_worktree('abandoned-wt', 'abandoned')

      stdout, _stderr, = run

      expect(stdout).to include('Removed abandoned (and 1 worktree)')
      expect(local_branches(repo)).not_to include('abandoned')
      expect(Dir.exist?(worktree)).to be false
    end

    it 'is kept while it is younger than 48 hours' do
      branch_created('recent', days: 1)

      stdout, _stderr, = run

      expect(stdout).to include('Skipping recent: no commits of its own yet')
      expect(local_branches(repo)).to include('recent')
    end

    it 'is kept when its worktree has uncommitted work, however old' do
      branch_created('abandoned', days: 10)
      worktree = add_worktree('abandoned-wt', 'abandoned')
      File.write(File.join(worktree, 'scratch.txt'), "in progress\n")

      stdout, _stderr, = run

      expect(stdout).to include('Skipping abandoned: worktree has modified or untracked files')
      expect(Dir.exist?(worktree)).to be true
    end

    it 'is kept when a live process is sitting in its worktree, however old' do
      branch_created('abandoned', days: 10)
      worktree = add_worktree('abandoned-wt', 'abandoned')

      stdout = with_process_in(worktree) { run.first }

      expect(stdout).to include('Skipping abandoned: a live process has its cwd inside the worktree')
      expect(Dir.exist?(worktree)).to be true
    end
  end

  # git itself does not count ignored files as dirt, so `worktree remove` would
  # delete them without a word - and an ignored file can be the only copy of
  # something (a plan, a note, a local database).
  describe 'ignored files in a worktree' do
    before do
      write_commit(repo, '.gitignore', "notes.txt\nlog/\n.env.local\n", 'ignore things')
      merged_branch(repo, 'feature')
    end

    it 'keeps the worktree when one holds something nothing can regenerate' do
      worktree = add_worktree('feature-wt', 'feature')
      File.write(File.join(worktree, 'notes.txt'), "only copy\n")

      stdout, _stderr, = run

      expect(stdout).to include('Skipping feature: worktree holds ignored files')
      expect(stdout).to include('notes.txt')
      expect(Dir.exist?(worktree)).to be true
    end

    it 'removes the worktree when the ignored files are regenerable build output' do
      worktree = add_worktree('feature-wt', 'feature')
      FileUtils.mkdir_p(File.join(worktree, 'log'))
      File.write(File.join(worktree, 'log', 'test.log'), "noise\n")

      stdout, _stderr, = run

      expect(stdout).to include('Removed feature (and 1 worktree)')
      expect(Dir.exist?(worktree)).to be false
    end

    it 'removes the worktree when the ignored file is a symlink' do
      worktree = add_worktree('feature-wt', 'feature')
      File.symlink(File.join(repo, 'README.md'), File.join(worktree, '.env.local'))

      stdout, _stderr, = run

      expect(stdout).to include('Removed feature (and 1 worktree)')
    end

    # The real .worktrees.yml is untracked, so it exists only in the main
    # checkout and no worktree of it carries a copy.
    it 'finds an untracked .worktrees.yml in the main checkout' do
      File.write(File.join(repo, '.worktrees.yml'), "copy:\n- notes.txt\n")
      worktree = add_worktree('feature-wt', 'feature')
      File.write(File.join(worktree, 'notes.txt'), "provisioned\n")

      stdout, _stderr, = run

      expect(stdout).to include('Removed feature (and 1 worktree)')
      expect(Dir.exist?(worktree)).to be false
    end

    it 'removes the worktree when the ignored file is one .worktrees.yml provisions' do
      write_commit(repo, '.worktrees.yml', "copy:\n- notes.txt\n", 'declare provisioning')
      git!(repo, 'checkout', '-q', 'feature')
      git!(repo, 'merge', '-q', 'master')
      git!(repo, 'checkout', '-q', 'master')
      worktree = add_worktree('feature-wt', 'feature')
      File.write(File.join(worktree, 'notes.txt'), "provisioned\n")

      stdout, _stderr, = run

      expect(stdout).to include('Removed feature (and 1 worktree)')
    end
  end

  describe 'a worktree stopped in an unfinished merge in a reftable repository' do
    let(:repo) { create_reftable_repo }

    it 'keeps the branch and its worktree' do
      merged_branch(repo, 'feature')
      write_commit(repo, 'master.txt', "master\n", 'advance master')
      worktree = add_worktree('feature-wt', 'feature')
      git!(worktree, 'merge', '--no-commit', '-s', 'ours', 'master')
      gitdir = git!(worktree, 'rev-parse', '--absolute-git-dir').strip
      expect(File.read(File.join(gitdir, 'HEAD')).strip).not_to eq('ref: refs/heads/feature')

      stdout, stderr, status = run

      expect(status).to be_success, stderr
      expect(stdout).to include('Skipping feature: branch is checked out or in the middle of an operation')
      expect(local_branches(repo)).to include('feature')
      expect(Dir.exist?(worktree)).to be true
    end
  end

  describe 'a worktree with an unreadable HEAD' do
    it 'still keeps its branch while an operation is unfinished' do
      merged_branch(repo, 'feature')
      write_commit(repo, 'master.txt', "master\n", 'advance master')
      worktree = add_worktree('feature-wt', 'feature')
      git!(worktree, 'merge', '--no-commit', '-s', 'ours', 'master')
      gitdir = git!(worktree, 'rev-parse', '--absolute-git-dir').strip
      File.chmod(0o000, File.join(gitdir, 'HEAD'))

      stdout, stderr, status = run

      expect(status).to be_success, stderr
      expect(stdout).to include('Skipping feature: branch is checked out or in the middle of an operation')
      expect(local_branches(repo)).to include('feature')
      expect(Dir.exist?(worktree)).to be true
    ensure
      File.chmod(0o644, File.join(gitdir, 'HEAD')) if gitdir
    end
  end

  describe 'a branch merged by squash' do
    it 'is removed when a merged PR has exactly its tip as head' do
      tip = squash_merged_branch('squashed')
      gh = fake_gh([{ headRefName: 'squashed', headRefOid: tip }])

      stdout, _stderr, = run(env: { 'BRANCH_REMOVE_MERGED_GH' => gh })

      expect(stdout).to include('Removed squashed')
      expect(local_branches(repo)).not_to include('squashed')
    end

    it 'is kept when it holds commits the merged PR never had' do
      old_tip = squash_merged_branch('squashed')
      git!(repo, 'checkout', '-q', 'squashed')
      write_commit(repo, 'later.txt', "later\n", 'work after the merge')
      git!(repo, 'checkout', '-q', 'master')
      gh = fake_gh([{ headRefName: 'squashed', headRefOid: old_tip }])

      stdout, _stderr, = run(env: { 'BRANCH_REMOVE_MERGED_GH' => gh })

      expect(stdout).not_to include('Removed squashed')
      expect(local_branches(repo)).to include('squashed')
    end

    it 'is kept when no merged PR matches it' do
      squash_merged_branch('squashed')
      gh = fake_gh([{ headRefName: 'other', headRefOid: 'a' * 40 }])

      run(env: { 'BRANCH_REMOVE_MERGED_GH' => gh })

      expect(local_branches(repo)).to include('squashed')
    end

    it 'is reported, not deleted, under --dry-run' do
      tip = squash_merged_branch('squashed')
      gh = fake_gh([{ headRefName: 'squashed', headRefOid: tip }])

      stdout, _stderr, = run('--dry-run', env: { 'BRANCH_REMOVE_MERGED_GH' => gh })

      expect(stdout).to include('Would remove squashed')
      expect(local_branches(repo)).to include('squashed')
    end

    it 'still cleans up ancestry-merged branches when gh is unavailable, and says so' do
      merged_branch(repo, 'feature')

      stdout, stderr, status = run

      expect(status).to be_success
      expect(stdout).to include('Removed feature')
      expect(stderr).to include('squash-merged branches were not checked')
    end
  end

  it 'rejects an unknown argument' do
    _stdout, stderr, status = run('--wat')

    expect(status).not_to be_success
    expect(stderr).to include('usage: git branch-remove-merged [--dry-run]')
  end
end
