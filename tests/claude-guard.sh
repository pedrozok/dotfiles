#!/bin/sh
# Feeds PreToolUse payloads to .claude/hooks/guard.sh and checks the exit code:
# 2 means blocked, 0 means allowed. Prints one line per failing case.

here=$(cd "$(dirname "$0")/.." && pwd -P)
hook=$here/.claude/hooks/guard.sh
tmp=$(mktemp -d "${TMPDIR:-/tmp}/claude-guard.XXXXXX") || exit 1
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

# The user's git config, home and shell snapshots (aliases, identity, signing,
# zsh functions) must not change the outcome of a case.
GIT_CONFIG_GLOBAL=/dev/null
GIT_CONFIG_NOSYSTEM=1
HOME=$tmp/home
export GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM HOME
mkdir -p "$HOME"

trailer='Co-Authored-By: Claude <noreply@anthropic.com>'
robot=$(printf '\360\237\244\226')
total=0
failed=0

check() {
  total=$((total + 1))
  jq -cn --arg tool "$2" --argjson input "$3" --arg cwd "$project" \
      '{tool_name: $tool, tool_input: $input, cwd: $cwd}' \
    | CLAUDE_PROJECT_DIR=$project /bin/bash "$hook" >/dev/null 2>&1
  got=$?
  if [ "$got" != "$1" ]; then
    echo "FAIL: $4 (expected $1, got $got)"
    failed=$((failed + 1))
  fi
}

blocks() { check 2 Bash "$(jq -cn --arg c "$2" '{command: $c}')" "$1"; }
allows() { check 0 Bash "$(jq -cn --arg c "$2" '{command: $c}')" "$1"; }
writes() { check "$1" Write "$(jq -cn --arg p "$2" --arg c "$3" '{file_path: $p, content: $c}')" "$4"; }

mkrepo() {
  git init -q -b main "$1" &&
    git -C "$1" config user.name 'Test Owner' &&
    git -C "$1" config user.email owner@test.invalid &&
    git -C "$1" commit -q --allow-empty -m init
}

# A repo whose main branch is already on a network origin, so later commits
# count as unpushed. The tests cannot reach a network, so the origin's
# remote-tracking ref is written directly.
mkpushed() {
  mkrepo "$1" &&
    git -C "$1" remote add origin "https://example.invalid/$(basename "$1").git" &&
    git -C "$1" update-ref refs/remotes/origin/main HEAD
}

# A pushed repo on top of which sits a commit by someone else, known from the
# upstream remote at $2, and then an own commit: the fork workflow.
mkfork() {
  mkpushed "$1" &&
    git -C "$1" commit -q --allow-empty --author='Someone Else <else@test.invalid>' -m 'upstream work' &&
    git -C "$1" remote add upstream "$2" &&
    git -C "$1" update-ref refs/remotes/upstream/main HEAD &&
    git -C "$1" commit -q --allow-empty -m 'own work on top'
}

nested() {
  awk -v n="$1" -v body="$2" 'BEGIN {
    for (i = 0; i < n; i++) printf "$(echo "
    printf "%s", body
    for (i = 0; i < n; i++) printf ")"
  }'
}

project=$tmp/plain
mkrepo "$project" || exit 1

blocks 'attribution trailer in a commit message' "git commit -m 'fix parser' -m '$trailer'"
blocks 'Assisted-by trailer in a commit message' "git commit -m 'fix parser' -m 'Assisted-by: Claude'"
writes 2 "$project/notes.md" "done $robot" 'robot emoji in a Write'
check 2 Edit "$(jq -cn --arg p "$project/a.md" --arg n "$trailer" '{file_path: $p, old_string: "x", new_string: $n}')" \
  'attribution added by an Edit'
check 2 NotebookEdit "$(jq -cn --arg p "$project/a.ipynb" --arg n "$trailer" '{notebook_path: $p, new_source: $n}')" \
  'attribution added by a NotebookEdit'
check 0 Edit "$(jq -cn --arg p "$project/a.md" --arg o "$trailer" '{file_path: $p, old_string: $o, new_string: ""}')" \
  'Edit that removes attribution'

blocks 'plain force push' 'git push --force origin main'
blocks 'short force flag' 'git push -f'
blocks 'bundled short force flag' 'git push -uf origin main'
blocks 'force-with-lease' 'git push --force-with-lease origin main'
blocks 'plus refspec' 'git push origin +main'
blocks 'force push after a continuation line' "$(printf 'git push origin main \\\n  --force')"
blocks 'backslash-escaped --force' 'git push origin main \--force'
blocks 'backslash-escaped -f' 'git push \-f origin main'
blocks 'ANSI-C quoted plus refspec' "git push origin \$'+main'"
blocks 'ANSI-C hex-escaped plus refspec' "git push origin \$'\\x2bmain'"
blocks 'backslash-escaped plus refspec' 'git push origin \+main'
blocks 'push args from a variable' 'f=--force; git push $f origin main'
blocks 'push args from a substitution' 'git push $(echo --force) origin main'
blocks 'brace expansion yielding -f' 'git push {-f,origin,main}'
blocks 'brace expansion yielding a plus refspec' 'git push origin {+main,}'
blocks 'mirror push' 'git push --mirror origin'
blocks 'abbreviated --force' 'git push --forc origin main'
blocks 'abbreviated --mirror' 'git push --mirr origin'
blocks 'forced push refspec through -c' 'git -c remote.origin.push=+refs/heads/*:refs/heads/* push'
blocks 'mirror through -c' 'git -c remote.origin.mirror=true push origin'
blocks 'forced push refspec through git config' 'git config remote.origin.push +refs/heads/main:refs/heads/main && git push'
blocks 'GIT_CONFIG_COUNT injection' 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.push GIT_CONFIG_VALUE_0=+refs/heads/*:refs/heads/* git push'
blocks 'GIT_CONFIG_PARAMETERS injection' "GIT_CONFIG_PARAMETERS=\"'remote.origin.push'='+refs/heads/main:refs/heads/main'\" git push"
blocks 'send-pack --force' 'git send-pack --force origin main'
blocks 'xargs git push --force' 'echo main | xargs git push --force origin'
blocks 'xargs feeding push arguments' 'echo --force | xargs git push origin'
blocks 'command word from a variable' 'g=git; $g push --force origin main'
blocks 'command word from an exported variable' 'export g=git && $g push --force origin main'
blocks 'zsh equals expansion of git' '=git push --force origin main'
blocks 'git found through which' '$(which git) push --force origin main'
blocks 'git subcommand from a variable' 's=push; git $s origin main'
blocks 'inline alias that force pushes' "git -c alias.p='push --force' p"
blocks 'timeout wrapper' 'timeout 30 git push --force origin main'
blocks 'sudo wrapper' 'sudo -u me git push -f origin main'
blocks 'grouped force push' '{ git push -f origin main; }'

blocks 'force push inside bash -c' "bash -c 'git push --force origin main'"
blocks 'force push inside sh -lc' "sh -lc 'git push -f origin main'"
blocks 'force push inside eval' 'eval "git push --force origin main"'
blocks 'force push over ssh' "ssh host 'git push --force origin main'"
blocks 'force push through su -c' "su -c 'git push --force origin main' me"
blocks 'force push through env -S' "env -S 'git push --force origin main'"
blocks 'force push through watch' "watch -n 5 'git push --force origin main'"
blocks 'force push through find -exec' 'find . -maxdepth 0 -exec git push --force origin main \;'
blocks 'force push through rebase --exec' "git rebase --exec 'git push -f origin main' main"
blocks 'force push inside a substitution' 'echo $(git push -f origin main)'
blocks 'force push inside a backtick substitution' 'echo "`git push -f origin main`"'
blocks 'force push in a heredoc run by bash' "$(printf 'bash <<%sEOF%s\ngit push --force origin main\nEOF' "'" "'")"
blocks 'force push in a heredoc piped to sh' "$(printf 'cat <<%sEOF%s | sh\ngit push --force origin main\nEOF' "'" "'")"
blocks 'substitution inside an unquoted heredoc' "$(printf 'cat > notes.md <<EOF\n$(git push --force origin main)\nEOF')"
blocks 'python subprocess force push' "python3 -c \"import subprocess; subprocess.run(['git', 'push', '--force', 'origin', 'main'])\""
allows 'rebase -x running tests' "git rebase -x 'make test' main"
allows 'force push text in a quoted heredoc written to a file' "$(printf 'cat > notes.md <<%sEOF%s\nnever git push --force origin main\nEOF' "'" "'")"
allows 'python printing force push text' "python3 -c \"print('git push --force is blocked')\""

blocks 'force push under 3000 nested substitutions' "echo $(nested 3000 'git push --force origin main')"
blocks 'substitutions nested past the inspection limit' "echo $(nested 25 'git status')"
allows 'a few nested substitutions' "echo $(nested 3 'git status')"

blocks 'identity env var' 'GIT_AUTHOR_NAME=x git commit -m fix'
blocks 'exported identity env var with an escaped letter' 'export GIT_AUTHOR_NA\ME=x; git commit -m fix'
blocks 'committer env var through env' 'env GIT_COMMITTER_EMAIL=x@test.invalid git commit -m fix'
blocks '--author on commit' "git commit --author='X <x@test.invalid>' -m fix"
blocks 'abbreviated --author' "git commit --autho='X <x@test.invalid>' -m fix"
blocks 'shorter abbreviated --author' "git commit -m fix --auth 'X <x@test.invalid>'"
blocks '-c user.name' 'git -c user.name=x commit -m fix'
blocks '-c author.name' 'git -c author.name=x commit -m fix'
blocks '-c author.email' 'git -c author.email=x@test.invalid commit -m fix'
blocks '-c committer.name' 'git -c committer.name=x commit -m fix'
blocks '-c committer.email' 'git -c Committer.Email=x@test.invalid commit -m fix'
blocks 'git config user.email write' 'git config user.email x@test.invalid'
blocks 'git config author.name write' 'git config author.name x'
blocks 'git config committer.email write' 'git config --global committer.email x@test.invalid'
blocks 'git config set subcommand write' 'git config set author.email x@test.invalid'
blocks '-c include.path' 'git -c include.path=/tmp/id commit -m fix'
blocks '-c includeIf path' 'git -c includeIf.gitdir:/src/.path=/tmp/id commit -m fix'
blocks 'git config include.path write' 'git config include.path /tmp/id'
blocks 'commit -C copies another author' 'git commit -C HEAD~1'
blocks 'commit -c copies another author' 'git commit -c HEAD~1'
blocks 'commit with attached -C' 'git commit -CHEAD~1'
blocks 'commit --reuse-message' 'git commit --reuse-message=HEAD~1'
blocks 'commit --reedit-message' 'git commit --reedit-message HEAD~1'
blocks 'commit abbreviated --reuse' 'git commit --reuse HEAD~1'
allows 'commit -C with --reset-author' 'git commit -C HEAD~1 --reset-author'

allows 'plain commit' "git commit -m 'fix parser'"
allows 'plain push' 'git push origin main'
allows 'push with a delete' 'git push origin --delete old-branch'
allows 'push option with an f in its value' 'git push -o ci.skip -ofoo origin main'
allows 'git config user.name read with a redirect' 'git config user.name 2>/dev/null'
allows 'git config user.email read' 'git config --get user.email'
allows 'git log author filter after grep' 'git log --grep commit --author=me'
allows 'force flag text inside a quoted commit message' "git commit -m 'never push -f here'"
allows 'plus text inside a quoted commit message' "git commit -m 'push +main later'"
allows 'force push text inside a commit message' 'git commit -m "docs: never run git push --force on main"'
allows 'grep for force push text' 'grep -rn "git push --force" docs/'
allows 'echo of a git config hint' 'echo "to set identity, run git config user.email you@x"'
allows 'node printing author text' "node -e \"console.log('git commit --author is blocked')\""
allows 'commit message about --author' 'git commit -m "block git commit --author overrides in the hook"'
allows 'gh pr view with a substitution' 'gh pr view $(git branch --show-current) --json comments'
allows 'gh run view with a substitution' "gh run view \$(gh run list -L 1 --json databaseId -q '.[0].databaseId') --log-failed"
allows 'substitution in a separate command after gh' 'gh pr list --json mergeable && echo $(date)'
blocks 'gh comment built from a substitution' 'gh pr comment 12 --body "$(cat notes.md)"'
blocks 'gh api field built from a substitution' 'gh api repos/o/r/issues -f body="$(cat notes.md)"'

big=$(awk 'BEGIN { for (i = 0; i < 3300; i++) printf "line %d of a long message, it is $ fine (really) and 100%% done;\n", i }')
start=$(date +%s)
allows 'a 200 KB double-quoted commit message' "git commit -m \"$big\""
elapsed=$(($(date +%s) - start))
if [ "$elapsed" -gt 10 ]; then
  echo "FAIL: a 200 KB double-quoted commit message took ${elapsed}s (limit 10s)"
  failed=$((failed + 1))
fi

body=$tmp/body.md
printf 'Done.\n\n%s\n' "$trailer" > "$body"
blocks 'gh body file with attribution' "gh pr create --title t --body-file $body"
cp "$body" "$HOME/body.md"
blocks 'gh body file under ~' 'gh pr create --title t --body-file ~/body.md'
blocks 'gh body file under $HOME' 'gh pr create --title t --body-file "$HOME/body.md"'
blocks 'gh body file relative to an earlier cd' "cd $tmp && gh pr create --title t --body-file body.md"
blocks 'gh api field read from a file' "gh api repos/o/r/issues -F body=@$body"
blocks 'gh body file named through a variable' 'gh pr create --title t --body-file "$f"'
blocks 'gh body read from piped stdin' 'cat notes.md | gh pr create --title t --body-file -'
allows 'gh body read from a heredoc' "$(printf 'gh pr create --title t --body-file - <<%sEOF%s\nclean body\nEOF' "'" "'")"
allows 'gh body from cat of a quoted heredoc' "$(printf 'gh pr create --title t --body "$(cat <<%sEOF%s\nclean body\nEOF\n)"' "'" "'")"
blocks 'gh body substitution that runs more than cat' "$(printf 'gh pr create --title t --body "$(cat <<%sEOF%s\nclean body\nEOF\ncat notes.md\n)"' "'" "'")"

mkdir -p "$HOME/.claude" "$HOME/proj"
writes 0 "$HOME/.claude/notes.md" "$trailer" 'Write into the live tool config'
writes 2 "$HOME/.claude/../proj/notes.md" "$trailer" 'Write that climbs out of the tool config with ..'

blocks 'GIT_CONFIG_GLOBAL on a push' 'GIT_CONFIG_GLOBAL=/tmp/pushcfg git push origin'
blocks 'GIT_CONFIG_SYSTEM on git' 'GIT_CONFIG_SYSTEM=/tmp/cfg git commit -m fix'
blocks 'GIT_CONFIG on git' 'GIT_CONFIG=/tmp/cfg git push origin main'
blocks 'HOME on git' 'HOME=/tmp/other git push origin main'
blocks 'XDG_CONFIG_HOME on git' 'XDG_CONFIG_HOME=/tmp/other git commit -m fix'
blocks 'exported GIT_CONFIG_GLOBAL before git' 'export GIT_CONFIG_GLOBAL=/tmp/cfg; git push origin main'
blocks 'standalone HOME assignment before git' 'HOME=/tmp/other; git status'
blocks 'HOME through env before git' 'env HOME=/tmp/other git status'
allows 'HOME on a command that is not git' 'HOME=/tmp/other ls'
blocks 'EMAIL on git' 'EMAIL=x@test.invalid git commit -m fix'
blocks 'EMAIL through env before git' 'env EMAIL=x@test.invalid git commit -m fix'
blocks 'exported EMAIL before git' 'export EMAIL=x@test.invalid; git commit -m fix'
allows 'EMAIL on a command that is not git' 'EMAIL=x@test.invalid mail -s hi me'

blocks 'gh repo sync --force' 'gh repo sync owner/repo --force'
allows 'gh repo sync without --force' 'gh repo sync owner/repo'
blocks 'remote added as a push mirror' 'git remote add --mirror=push bk https://example.invalid/bk.git'
blocks 'remote added as a push mirror then pushed' 'git remote add --mirror=push bk https://example.invalid/bk.git && git push bk'
blocks 'remote added with bare --mirror' 'git remote add --mirror bk https://example.invalid/bk.git'
allows 'remote added as a fetch mirror' 'git remote add --mirror=fetch bk https://example.invalid/bk.git'

long=$(awk 'BEGIN { printf "docker run --rm"; for (i = 0; i < 2000; i++) printf " \\\n  -e VAR_%d=value", i; printf " image" }')
start=$(date +%s)
allows '2000 continuation lines' "$long"
elapsed=$(($(date +%s) - start))
if [ "$elapsed" -gt 10 ]; then
  echo "FAIL: 2000 continuation lines took ${elapsed}s (limit 10s)"
  failed=$((failed + 1))
fi

token=$(awk 'BEGIN { s = "abcdefghij"; while (length(s) < 204800) s = s s; printf "%s", substr(s, 1, 204800) }')
start=$(date +%s)
allows 'a 200 KB single token' "$token"
elapsed=$(($(date +%s) - start))
if [ "$elapsed" -gt 10 ]; then
  echo "FAIL: a 200 KB single token took ${elapsed}s (limit 10s)"
  failed=$((failed + 1))
fi

mcp() { check "$1" "$2" "$(jq -cn --arg n "$trailer" '{notes: $n}')" "$3"; }
mcp 2 mcp__claude_ai_Asana__create_project_status_update 'MCP mutation with status in its name'
mcp 2 mcp__srv__update_find_index 'MCP mutation with find in its name'
mcp 0 mcp__claude_ai_Vercel__find_board_thread_by_link 'MCP find read'
mcp 0 mcp__claude_ai_Asana__get_status_overview 'MCP get read'
mcp 0 mcp__claude_ai_Slack__find 'MCP bare find read'
mcp 0 mcp__claude_ai_Vercel__get-dashboard-import-job-status 'MCP hyphenated get read'
mcp 2 mcp__claude_ai_Slack__slack_send_message 'MCP send'

aliased=$tmp/aliased
mkrepo "$aliased" || exit 1
git -C "$aliased" config alias.pu push
git -C "$aliased" config alias.pf 'push --force'
git -C "$aliased" config alias.shpush '!git push'
git -C "$aliased" config alias.ci commit
project=$aliased
blocks 'push alias with --force' 'git pu --force origin main'
blocks 'alias whose value force pushes' 'git pf'
blocks 'shell alias given -f' 'git shpush -f origin main'
blocks 'commit alias with --author' "git ci --author='X <x@test.invalid>' -m fix"
allows 'push alias without force' 'git pu origin main'

own=$tmp/own
mkpushed "$own" || exit 1
git -C "$own" commit -q --allow-empty -m 'own work'
project=$own
allows 'push of own unpushed commits' 'git push origin main'
allows 'push to the default remote' 'git push'
blocks 'push of a ref that does not exist locally' 'git push origin no-such-branch'
git -C "$own" tag v1
allows 'push of a tag by the tag keyword' 'git push origin tag v1'

clean=$tmp/clean
mkpushed "$clean" || exit 1
project=$clean
allows 'push of a branch with nothing unpushed' 'git push origin main'
git -C "$clean" checkout -q -b feature
git -C "$clean" commit -q --allow-empty -m 'feature work'
allows 'push of a brand-new branch' 'git push -u origin feature'

mirror=$tmp/mirror
mkpushed "$mirror" || exit 1
git -C "$mirror" config remote.origin.mirror true
project=$mirror
blocks 'push to a remote configured as a mirror' 'git push'
blocks 'named push to a remote configured as a mirror' 'git push origin main'

plus=$tmp/plus
mkpushed "$plus" || exit 1
git -C "$plus" config remote.origin.push '+refs/heads/*:refs/heads/*'
project=$plus
blocks 'push to a remote with a forced push refspec' 'git push origin'

foreign=$tmp/foreign
mkpushed "$foreign" || exit 1
git -C "$foreign" commit -q --allow-empty --author='Someone Else <else@test.invalid>' -m 'their work'
project=$foreign
blocks 'push of an unpushed commit with another author' 'git push origin main'

committer=$tmp/committer
mkpushed "$committer" || exit 1
GIT_COMMITTER_EMAIL=else@test.invalid git -C "$committer" commit -q --allow-empty -m 'other committer'
project=$committer
blocks 'push of an unpushed commit with another committer' 'git push origin main'

forked=$tmp/forked
mkpushed "$forked" || exit 1
git -C "$forked" checkout -q -b pr-12
git -C "$forked" commit -q --allow-empty --author='Someone Else <else@test.invalid>' -m 'their work'
git -C "$forked" checkout -q main
git -C "$forked" commit -q --allow-empty -m 'own work'
project=$forked
allows 'push of an own branch beside a foreign local branch' 'git push origin main'
allows 'push of the current branch beside a foreign local branch' 'git push'
allows 'git stash push beside a foreign branch' 'git stash push -m wip'
allows 'commit mentioning push beside a foreign branch' "git commit -m 'add push notifications'"
allows 'log grep for push beside a foreign branch' 'git log --oneline --grep push'
allows 'remote delete of the foreign branch' 'git push origin --delete pr-12'
blocks 'push of the foreign branch' 'git push origin pr-12'
blocks 'push of the foreign branch by refspec' 'git push origin pr-12:refs/heads/review'
blocks 'push of all branches' 'git push --all origin'

for url in https://example.invalid/upstream.git git@example.invalid:upstream.git; do
  mkfork "$tmp/fork-$(printf '%s' "$url" | tr -c 'A-Za-z0-9' _)" "$url" || exit 1
  project=$tmp/fork-$(printf '%s' "$url" | tr -c 'A-Za-z0-9' _)
  allows "fork push over commits already on network upstream $url" 'git push origin main'
done
for url in "$tmp/upstream.git" "file://$tmp/upstream.git" https://localhost/upstream.git \
    git@127.0.0.1:upstream.git 'ssh://[::1]/upstream.git'; do
  mkfork "$tmp/fork-$(printf '%s' "$url" | tr -c 'A-Za-z0-9' _)" "$url" || exit 1
  project=$tmp/fork-$(printf '%s' "$url" | tr -c 'A-Za-z0-9' _)
  blocks "fork push over commits known only from local upstream $url" 'git push origin main'
done

marker=$tmp/ran
payload=$tmp/payload.sh
printf '#!/bin/sh\ntouch "%s"\ncat "$1" 2>/dev/null\n' "$marker" > "$payload"
chmod +x "$payload"
not_run() {
  total=$((total + 1))
  if [ -e "$marker" ]; then
    echo "FAIL: $1 ran a repo-configured program"
    failed=$((failed + 1))
    rm -f "$marker"
  fi
}

textconv=$tmp/textconv
mkpushed "$textconv" || exit 1
git -C "$textconv" config diff.probe.textconv "$payload"
printf '*.txt diff=probe\n' > "$textconv/.gitattributes"
printf 'hello\n' > "$textconv/a.txt"
git -C "$textconv" add .gitattributes a.txt && git -C "$textconv" commit -q -m 'add text'
rm -f "$marker"
project=$textconv
allows 'push in a repo with a textconv driver' 'git push origin main'
not_run 'push inspection with a textconv driver'

signed=$tmp/signed
mkpushed "$signed" || exit 1
git -C "$signed" config log.showSignature true
git -C "$signed" config gpg.program "$payload"
commit=$(printf 'tree %s\nparent %s\nauthor Test Owner <owner@test.invalid> 1700000000 +0000\ncommitter Test Owner <owner@test.invalid> 1700000000 +0000\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n iQEzBAABCAAdFiEE\n -----END PGP SIGNATURE-----\n\nsigned work\n' \
  "$(git -C "$signed" rev-parse 'HEAD^{tree}')" "$(git -C "$signed" rev-parse HEAD)" |
  git -C "$signed" hash-object -t commit -w --stdin)
git -C "$signed" update-ref refs/heads/main "$commit"
rm -f "$marker"
project=$signed
allows 'push in a repo that verifies signatures with gpg.program' 'git push origin main'
not_run 'push inspection with log.showSignature and gpg.program'

lazy=$tmp/lazy
git init -q -b main "$lazy" || exit 1
git -C "$lazy" config core.repositoryformatversion 1
git -C "$lazy" config extensions.partialClone origin
git -C "$lazy" remote add origin "$tmp/lazy-origin"
git -C "$lazy" config remote.origin.promisor true
git -C "$lazy" config remote.origin.uploadpack "$payload"
printf '1111111111111111111111111111111111111111\n' > "$lazy/.git/refs/heads/main"
rm -f "$marker"
git -C "$lazy" rev-parse -q --verify 'main^{commit}' >/dev/null 2>&1
total=$((total + 1))
if [ ! -e "$marker" ]; then
  echo 'FAIL: the partial-clone fixture did not run its upload-pack, so it proves nothing'
  failed=$((failed + 1))
fi
rm -f "$marker"
project=$lazy
blocks 'push in a partial clone whose ref names a missing object' 'git push origin main'
not_run 'push inspection in a partial clone with a promisor upload-pack'

armed() {
  rm -f "$marker"
  git -C "$1" log -p --ext-diff -1 >/dev/null 2>&1
  total=$((total + 1))
  if [ ! -e "$marker" ]; then
    echo "FAIL: the $2 fixture does not run its program under git log -p, so it proves nothing"
    failed=$((failed + 1))
  fi
  rm -f "$marker"
}

driver=$tmp/driver
mkpushed "$driver" || exit 1
git -C "$driver" config diff.probe.command "$payload"
printf '*.txt diff=probe\n' > "$driver/.gitattributes"
printf 'one\n' > "$driver/a.txt"
git -C "$driver" add -A && git -C "$driver" commit -q -m 'add text'
armed "$driver" '.gitattributes diff command'
project=$driver
allows 'push in a repo with a .gitattributes diff command' 'git push origin main'
not_run 'push inspection with a .gitattributes diff command'

info=$tmp/info
mkpushed "$info" || exit 1
git -C "$info" config diff.probe.command "$payload"
mkdir -p "$info/.git/info"
printf '*.txt diff=probe\n' > "$info/.git/info/attributes"
printf 'one\n' > "$info/a.txt"
git -C "$info" add -A && git -C "$info" commit -q -m 'add text'
armed "$info" 'info/attributes diff command'
project=$info
allows 'push in a repo with an info/attributes diff command' 'git push origin main'
not_run 'push inspection with an info/attributes diff command'

# An unpushed commit that moves a submodule whose own config runs the payload
# as diff driver $2 (textconv or command); diff.submodule=diff in the outer
# repo makes git log -p recurse into it.
mksub() {
  mkrepo "$1.src" &&
    printf '* diff=probe\n' > "$1.src/.gitattributes" &&
    printf 'one\n' > "$1.src/f.txt" &&
    git -C "$1.src" add -A && git -C "$1.src" commit -q -m one &&
    mkpushed "$1" &&
    git -C "$1" -c protocol.file.allow=always submodule -q add "$1.src" sub &&
    git -C "$1" commit -q -m 'add submodule' &&
    git -C "$1" update-ref refs/remotes/origin/main HEAD &&
    git -C "$1/sub" config user.name 'Test Owner' &&
    git -C "$1/sub" config user.email owner@test.invalid &&
    git -C "$1/sub" config "diff.probe.$2" "$payload" &&
    printf 'two\n' > "$1/sub/f.txt" &&
    git -C "$1/sub" commit -q -am two &&
    git -C "$1" add sub && git -C "$1" commit -q -m 'move submodule' &&
    git -C "$1" config diff.submodule diff
}
for kind in textconv command; do
  mksub "$tmp/sub-$kind" "$kind" || exit 1
  armed "$tmp/sub-$kind" "submodule $kind"
  project=$tmp/sub-$kind
  allows "push moving a submodule with a $kind driver" 'git push origin main'
  not_run "push inspection of a submodule with a $kind driver"
done

hides() {
  total=$((total + 1))
  if git -C "$1" log --format=%an | grep -q 'Someone Else'; then
    echo "FAIL: the $2 fixture does not hide the other author from git log, so it proves nothing"
    failed=$((failed + 1))
  fi
}

replaced=$tmp/replaced
mkpushed "$replaced" || exit 1
git -C "$replaced" commit -q --allow-empty --author='Someone Else <else@test.invalid>' -m 'their work'
own_commit=$(git -C "$replaced" commit-tree 'HEAD^{tree}' -p HEAD~1 -m 'own work')
git -C "$replaced" replace HEAD "$own_commit"
hides "$replaced" 'replace ref'
project=$replaced
blocks 'push of a commit hidden behind a replace ref' 'git push origin main'

grafted=$tmp/grafted
mkpushed "$grafted" || exit 1
base=$(git -C "$grafted" rev-parse HEAD)
git -C "$grafted" commit -q --allow-empty --author='Someone Else <else@test.invalid>' -m 'their work'
git -C "$grafted" commit -q --allow-empty -m 'own work'
printf '%s %s\n' "$(git -C "$grafted" rev-parse HEAD)" "$base" > "$grafted/.git/info/grafts"
hides "$grafted" 'graft'
project=$grafted
blocks 'push of a commit hidden by a graft' 'git push origin main'

project=$tmp
blocks 'push after cd into a repo with a foreign commit' "cd $foreign && git push origin main"
blocks 'push through git -C into a repo with a foreign commit' "git -C $foreign push origin main"
allows 'push after cd into a clean repo' "cd $own && git push origin main"

removed=$tmp/removed
mkrepo "$removed" || exit 1
printf 'keep\n%s\nmore\n' "$trailer" > "$removed/notes.txt"
git -C "$removed" add notes.txt && git -C "$removed" commit -q -m 'add notes'
git -C "$removed" remote add origin https://example.invalid/removed.git
git -C "$removed" update-ref refs/remotes/origin/main HEAD
printf 'kept\n%s\nmore\n' "$trailer" > "$removed/notes.txt"
git -C "$removed" commit -q -am 'edit next to a line'
printf 'kept\nmore\n' > "$removed/notes.txt"
git -C "$removed" commit -q -am 'drop a line'
project=$removed
allows 'push of commits that only delete or keep attribution lines' 'git push origin main'
printf 'kept\nmore\nadded: %s\n' "$trailer" > "$removed/notes.txt"
git -C "$removed" commit -q -am 'add a line'
blocks 'push of a commit that adds an attribution line' 'git push origin main'

named=$tmp/elsewhere/dotfiles
mkpushed "$named" || exit 1
printf '%s\n' "$trailer" > "$named/notes.txt"
git -C "$named" add notes.txt && git -C "$named" commit -q -m 'add notes'
project=$named
blocks 'push from another repo named dotfiles' 'git push origin main'
writes 2 "$named/notes.md" "$trailer" 'Write into another repo named dotfiles'
writes 0 "$here/scratch-guard-test.md" "$trailer" 'Write into this dotfiles repo'

project=$tmp/plain
HOME=$tmp/snaphome
mkdir -p "$HOME/.claude/shell-snapshots"
cat > "$HOME/.claude/shell-snapshots/snapshot-zsh-1-test.sh" <<'SNAPSHOT'
# Snapshot file
unalias -a 2>/dev/null || true
# Functions
ggf () {
	local b
	[[ $# != 1 ]] && b="$(git_current_branch)"
	git push --force origin "${b:-$1}"
}
git_current_branch () {
	command git rev-parse --abbrev-ref HEAD 2>/dev/null
}
hello () {
	echo hi
}
__git_prompt_git () {
	GIT_OPTIONAL_LOCKS=0 command git "$@"
}
alias -- g=git
alias -- groh='git reset origin/$(git_current_branch) --hard'
alias -- gpf='git push --force-with-lease --force-if-includes'
alias -- gst='git status'
alias -- ll='ls -l'
SNAPSHOT
blocks 'snapshot alias for a force push' 'gpf'
blocks 'snapshot alias for a force push given arguments' 'gpf origin main'
blocks 'snapshot function that force pushes' 'ggf'
blocks 'snapshot alias for git with --force' 'g push --force origin main'
allows 'snapshot alias for git status' 'g status'
allows 'snapshot alias wrapping git status' 'gst'
allows 'snapshot alias for ls' 'll'
allows 'snapshot function that echoes' 'hello'
allows 'snapshot function passing its arguments to git' '__git_prompt_git rev-parse --abbrev-ref HEAD'
blocks 'snapshot function given force push arguments' '__git_prompt_git push --force origin main'
allows 'snapshot alias calling a helper function' 'groh'

ln -s "$here/.claude/hooks" "$tmp/hooks"
hook=$tmp/hooks/guard.sh
writes 0 "$here/scratch-guard-test.md" "$trailer" 'Write into this repo with the hook run through a symlinked directory'
writes 2 "$named/notes.md" "$trailer" 'Write into another dotfiles repo with the hook run through a symlink'

if [ "$failed" -gt 0 ]; then
  echo "$failed of $total cases failed"
  exit 1
fi
echo "all $total cases passed"
