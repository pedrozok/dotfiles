#!/bin/bash
# PreToolUse guard: my work ships under my name only - keep tool attribution out
# of anything that leaves the machine. Fires on Bash, Write, Edit, NotebookEdit,
# and MCP tools. Read-only inspection (git log/show/grep/diff, MCP reads) is
# never blocked, so history audits still work. Belt-and-braces on top of the
# blanked "attribution" setting.

payload=$(cat)

markers='(co-authored|assisted)-by:.{0,60}(claude|anthropic)'
markers+='|noreply@anthropic\.com'
markers+='|generated (with|by).{0,25}claude'
markers+='|claude\.(com|ai)/(claude-)?code'
markers+='|'"$(printf '\360\237\244\226')"  # robot emoji, octal bytes so bash 3.2 printf works and this file stays ASCII

tool=$(printf '%s' "$payload" | grep -oE '"tool_name"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/.*"([^"]*)"$/\1/')

block() { printf '%s\n' "$1" >&2; exit 2; }
has() { printf '%s' "$payload" | grep -qiE "$1"; }
# The hook runs outside the sandbox, so its own git calls must not start any
# program the inspected repo configures (fsmonitor, hooks, signature
# verification, external diff, a partial clone's lazy fetch through its
# promisor remote, a submodule's own diff drivers); patch output also needs
# --no-textconv, which unlike -c does not reach the git run for a submodule.
# Replace refs and grafts are off too: they would show the scans a different
# history from the objects a push really sends.
inert_git() {
  GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null \
    git -c core.fsmonitor=false -c core.hooksPath=/dev/null \
    -c log.showSignature=false -c diff.external= -c protocol.file.allow=never \
    -c diff.submodule=short --no-pager "$@"
}

# This dotfiles repo quotes the markers by design. Find it from the hook's real
# location (~/.claude/hooks is a symlink into it), never by name, and only when
# the hook sits in its checkout: a copied hook exempts nothing.
self=$0
while [ -L "$self" ]; do
  link=$(readlink "$self")
  case $link in /*) self=$link ;; *) self=$(dirname "$self")/$link ;; esac
done
hook_dir=$(cd -P "$(dirname "$self")" && pwd -P)
self_repo=$(inert_git -C "$hook_dir" rev-parse --show-toplevel 2>/dev/null)
[ "$hook_dir" = "$self_repo/.claude/hooks" ] || self_repo=''

# Write/Edit/NotebookEdit: scan only the text the tool adds, so an edit that
# removes attribution goes through. Exempt the live tool config under $HOME and
# this dotfiles repo, which legitimately quote the marker strings. Other repos'
# .claude/.codex directories are NOT exempt - their content is committed and
# leaves the machine.
case "$tool" in
  Write|Edit|NotebookEdit)
    fpath=$(printf '%s' "$payload" | grep -oE '"(file|notebook)_path"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed -E 's/.*"([^"]*)"$/\1/')
    # Compare resolved directories, so $HOME/.claude/../proj is not exempt; a
    # path that cannot be resolved and still holds . or .. is never exempt.
    fdir=''
    [ -z "$fpath" ] || fdir=$(cd -P "$(dirname "$fpath")" 2>/dev/null && pwd -P)
    if [ -z "$fdir" ]; then
      case "$fpath" in ''|*/./*|*/../*|*/.|*/..) ;; *) fdir=$(dirname "$fpath") ;; esac
    fi
    if [ -n "$fdir" ]; then
      for exempt in "$HOME/.claude" "$HOME/.codex" "$self_repo"; do
        [ -n "$exempt" ] || continue
        exempt=$(cd -P "$exempt" 2>/dev/null && pwd -P) || continue
        case "$fdir/" in "$exempt"/*) exit 0 ;; esac
      done
    fi
    case "$(basename "$fpath")" in
      CLAUDE.md|CLAUDE.local.md|AGENTS.md|.mcp.json|.gitignore.local) exit 0 ;;
    esac
    added=$(printf '%s' "$payload" | jq -r '.tool_input | [.content, .new_string, .new_source] | map(strings) | join("\n")' 2>/dev/null) || added=$payload
    if printf '%s' "$added" | grep -qiE "$markers"; then
      block "Blocked: this file content contains tool attribution (co-author trailer / generated-with footer / vendor link / robot emoji). Personal policy: work is authored under my name only. Remove the text entirely - do not rephrase, encode, or route it through a file."
    fi
    exit 0 ;;
esac

# MCP mutations (PRs, issues, comments, reviews) never reach the Bash scanner:
# scan their input directly. Reads stay exempt so audits work; the read verb
# must lead the tool's own name (mcp__<server>__get_x), since a verb further in
# (create_project_status_update) says nothing about what the tool does.
case "$tool" in
  mcp__*)
    if printf '%s' "${tool#mcp__*__}" | grep -qE '^(fetch|get|list|read|search|view|find)([_-]|[[:upper:]]|$)'; then
      exit 0
    fi
    if has "$markers"; then
      block "Blocked: this tool input contains tool attribution (co-author trailer / generated-with footer / vendor link / robot emoji). Remove the text entirely - do not rephrase or encode it."
    fi
    exit 0 ;;
esac

[ "$tool" = "Bash" ] || exit 0

# Work on the decoded command via jq; fall back to the raw JSON-escaped payload
# when jq is missing (the text checks still hold, the parsed ones get weaker).
cmd=$(printf '%s' "$payload" | jq -r '(.tool_input.command // empty) | if type == "array" then join(" ") else . end' 2>/dev/null) || cmd=''
[ -n "$cmd" ] || cmd=$payload
nl='
'
us=$(printf '\037')
rs=$(printf '\036')
# Joined in awk: bash 3.2 pattern substitution is quadratic in the matches.
cmd=$(printf '%s' "$cmd" | awk 'BEGIN { RS = "\001" } { gsub(/\\\n/, ""); printf "%s", $0 }')
base_dir=$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null)
[ -n "$base_dir" ] || base_dir=${CLAUDE_PROJECT_DIR:-$PWD}
root=$(inert_git -C "$base_dir" rev-parse --show-toplevel 2>/dev/null)
# Quote- and backslash-stripped copy for the text checks, so quoting or escaping
# part of a name (GIT_AUTHOR_NA\ME) does not hide it. The file-path extraction
# below uses $cmd, which needs the quotes to bound paths with spaces.
scan=$(printf '%s' "$cmd" | tr -d "\"'\\\\")
has_cmd() { printf '%s' "$scan" | grep -qiE "$1"; }

aliases=''
if [ -n "$root" ] && inert_git -C "$root" rev-parse --git-dir >/dev/null 2>&1; then
  aliases=$(inert_git -C "$root" config --get-regexp '^alias\.' 2>/dev/null)
fi
# An alias that expands to an outbound verb (ci = commit) counts as that verb in
# the attribution check.
alias_outbound=''
while read -r akey aval; do
  an=${akey#alias.}
  case "$an" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
  case " $aval " in
    *[!A-Za-z-]commit[!A-Za-z-]*|*[!A-Za-z-]push[!A-Za-z-]*|*[!A-Za-z-]tag[!A-Za-z-]*|\
*[!A-Za-z-]am[!A-Za-z-]*|*[!A-Za-z-]apply[!A-Za-z-]*|*[!A-Za-z-]notes[!A-Za-z-]*|\
*cherry-pick*|*send-email*|*rebase*|*revert*)
      alias_outbound="$alias_outbound|$an" ;;
  esac
done <<ALIASES
$aliases
ALIASES

identity_msg='Blocked: git author/committer identity overrides are forbidden. Commit with the configured identity.'
force_msg='Blocked: force pushes are forbidden. Create a new commit or branch instead.'
opaque_msg='Blocked: push arguments built from variables, substitutions or xargs cannot be checked for force flags. Spell them out (HEAD names the current branch).'
deep_msg='Blocked: this command nests substitutions or shells too deeply to inspect, or could not be parsed. Simplify it.'
uninspectable_msg='Blocked: the commits in this push could not be inspected safely (a pushed ref does not resolve locally or git log failed). Push refs that exist locally with all their objects.'

# Identity and config never come from the environment: GIT_CONFIG_PARAMETERS
# and GIT_CONFIG_COUNT/KEY_n/VALUE_n can set any key, identity and push
# refspecs included.
if has_cmd '(^|[^A-Za-z0-9_])GIT_(AUTHOR|COMMITTER)_(NAME|EMAIL|DATE):?='; then
  block "$identity_msg"
fi
if has_cmd '(^|[^A-Za-z0-9_])GIT_CONFIG_(PARAMETERS|COUNT|KEY_[^=[:space:]]*|VALUE_[^=[:space:]]*):?='; then
  block "Blocked: GIT_CONFIG_* variables inject git config (identity, push refspecs) that cannot be inspected. Pass a literal git -c instead."
fi

# Claude's Bash runs zsh with the aliases and functions saved in the newest
# shell snapshot, so a command name like gpf or ggf is resolved through it.
snap=$(ls -t "$HOME"/.claude/shell-snapshots/snapshot-* 2>/dev/null | head -1)
snap_names=''
if [ -n "$snap" ]; then
  # Only functions whose body runs git or gh can push or commit, and skipping
  # the rest keeps large libraries such as nvm cheap to inspect.
  snap_names="|$(awk '/^alias -- /{ s = substr($0, 10); print substr(s, 1, index(s, "=") - 1); next }
    /^[^ \t].* \(\) \{$/{ fn = substr($0, 1, length($0) - 5); hit = 0; next }
    fn != "" && $0 == "}" { if (hit) print fn; fn = ""; next }
    fn != "" && $0 ~ /(^|[^A-Za-z0-9_-])(git|gh)([^A-Za-z0-9_-]|$)/ { hit = 1 }' "$snap" | tr '\n' '|')"
fi
snap_def='
f && $0 == "}" { f = 0; done = 1; next }
f { body = body $0 "\n"; next }
!done && $0 == n " () {" { f = 1; next }
index($0, "alias -- " n "=") == 1 { a = substr($0, length(n) + 11); al = 1 }
END { if (al) printf "A%s", a; else if (done) printf "F%s", body }
'

# The git and gh checks parse the command the way the shell does (quotes,
# escapes, $'...', substitutions, heredocs, redirections), so quoting a flag
# does not hide it and flag-like text inside a quoted message does not trip it.
# Output: one line per word, prefixed W (literal), V (holds a parameter
# expansion) or C (holds a command substitution), newlines inside a word as
# \036, H where a heredoc or here-string feeds stdin, and S between simple
# commands. Only text the shell runs is parsed again as commands: $(...) and
# backtick bodies, heredocs fed to a shell, and (in run_cmd) the scripts given
# to bash -c, eval, ssh and the like. Everything else is data. Unquoted braces
# are expanded; nesting past MAXD or a brace expansion past 4096 words exits
# 3, which the caller turns into a block.
tokenizer='
function at(s, c) { return c == "" ? 0 : index(s, c) }
function add(d, t) { W[d] = W[d] t; IN[d] = 1 }
function mark(d, f) { if (FL[d] < f) FL[d] = f; IN[d] = 1 }
function endw(d,   v, b) {
  if (IN[d]) {
    v = W[d]
    if (HDW[d]) {
      HDN[d]++; HDQ[d, HDN[d]] = v; HDT[d, HDN[d]] = HDW[d] == 2; HDU[d, HDN[d]] = !QT[d]; HDW[d] = 0
    } else if (SK[d]) {
      if (SK[d] == 2 && SH[d]) Q[++QN] = v
      SK[d] = 0
    } else {
      if (length(v) < 256) { b = v; sub(/.*\//, "", b); if (b ~ /^(bash|sh|zsh|dash|ksh|ssh)$/) SH[d] = 1 }
      gsub(/\n/, "\036", v)
      if (BR[d] && !FL[d]) { BN = 0; brace(v, d) }
      else put(d, substr("WVC", FL[d] + 1, 1) v "\n")
    }
  }
  IN[d] = 0; W[d] = ""; FL[d] = 0; QT[d] = 0; BR[d] = 0
}
# Brace expansion of an unquoted word (git push {-f,x} is git push -f x); an
# expansion too large to enumerate is refused like deep nesting.
function brace(v, d,   s, e, rest, body, pre, post, k) {
  s = index(v, "{")
  if (s) { rest = substr(v, s + 1); e = index(rest, "}") }
  if (!s || !e || !index(substr(rest, 1, e - 1), ",")) { put(d, "W" v "\n"); return }
  body = substr(rest, 1, e - 1); pre = substr(v, 1, s - 1); post = substr(rest, e + 1)
  while (1) {
    if (++BN > 4096) { printf "X\n"; exit 3 }
    k = index(body, ",")
    brace(pre (k ? substr(body, 1, k - 1) : body) post, d)
    if (!k) break
    body = substr(body, k + 1)
  }
}
function sep(d) { endw(d); SK[d] = 0; put(d, "S\n") }
# Nested levels buffer their words so they do not land inside the enclosing
# command; the top level prints as it goes, since growing one string is
# quadratic in awk.
function put(d, s) { if (d) B[d] = B[d] s; else printf "%s", s }
function nest(i, d,   j) {
  if (d >= MAXD) { printf "X\n"; exit 3 }
  j = tok(i, d + 1)
  XP[++XN] = B[d + 1]
  add(d, substr(src, i, j - i))
  return j
}
function dq(i, d,   c, c2, j) {
  IN[d] = 1; QT[d] = 1
  while (i <= N) {
    c = C[i]
    if (c == "\"") return i + 1
    if (c == "\\") {
      c2 = C[i + 1]
      if (c2 == "\n") { i += 2; continue }
      if (at("$`\"\\", c2)) { add(d, c2); i += 2; continue }
      add(d, c); i++; continue
    }
    if (c == "$" && !at("\047\"", C[i + 1])) { i = dollar(i, d); continue }
    if (c == "`") { i = btick(i, d); continue }
    j = i + 1
    while (j <= N && !at("\"\\$`", C[j])) j++
    add(d, substr(src, i, j - i)); i = j
  }
  return i
}
function ansi(i, d,   c, c2, v, n, k, h, j) {
  v = ""; QT[d] = 1
  while (i <= N) {
    c = C[i]
    if (c == "\047") { i++; break }
    if (c != "\\") {
      j = i + 1
      while (j <= N && C[j] != "\047" && C[j] != "\\") j++
      v = v substr(src, i, j - i); i = j; continue
    }
    c2 = C[i + 1]; i += 2
    if (c2 == "x") {
      n = 0; k = 0
      while (k < 2 && (h = at("0123456789abcdef", tolower(C[i])))) { n = n * 16 + h - 1; i++; k++ }
      v = v (k ? sprintf("%c", n) : "\\x")
    } else if (at("01234567", c2)) {
      n = c2 + 0; k = 1
      while (k < 3 && (h = at("01234567", C[i]))) { n = n * 8 + h - 1; i++; k++ }
      v = v sprintf("%c", n)
    } else if (c2 == "n") v = v "\n"
    else if (c2 == "t") v = v "\t"
    else if (c2 == "e" || c2 == "E") v = v "\033"
    else if (at("\\\047\"?", c2)) v = v c2
    else v = v "\\" c2
  }
  add(d, v)
  return i
}
function btick(i, d,   c, c2, v, j) {
  i++; v = ""
  while (i <= N) {
    c = C[i]
    if (c == "`") { i++; break }
    if (c == "\\") { c2 = C[i + 1]; v = v (at("$`\\", c2) ? c2 : c c2); i += 2; continue }
    j = i + 1
    while (j <= N && C[j] != "`" && C[j] != "\\") j++
    v = v substr(src, i, j - i); i = j
  }
  Q[++QN] = v
  add(d, "`" v "`"); mark(d, 2)
  return i
}
function dollar(i, d,   c2, j, depth, e, v) {
  c2 = C[i + 1]
  if (c2 == "\047") return ansi(i + 2, d)
  if (c2 == "\"") return dq(i + 2, d)
  if (c2 == "(") { add(d, "$("); mark(d, 2); return nest(i + 2, d) }
  if (c2 == "{") {
    j = i + 2; depth = 1
    while (j <= N && depth > 0) { e = C[j]; if (e == "{") depth++; else if (e == "}") depth--; j++ }
    v = substr(src, i, j - i)
    if (v ~ /\$\(|`/) { Q[++QN] = substr(src, i + 2, j - i - 3); mark(d, 2) } else mark(d, 1)
    add(d, v)
    return j
  }
  if (c2 ~ /[A-Za-z_]/) {
    j = i + 1
    while (j <= N && C[j] ~ /[A-Za-z0-9_]/) j++
    add(d, substr(src, i, j - i)); mark(d, 1)
    return j
  }
  if (at("0123456789@*#?$!-", c2)) { add(d, "$" c2); mark(d, 1); return i + 2 }
  add(d, "$")
  return i + 1
}
# An unquoted heredoc body is data, but its substitutions still run.
function expand(i, e, d,   c, x) {
  x = d + 1
  IN[x] = 0; W[x] = ""; FL[x] = 0
  while (i < e) {
    c = C[i]
    if (c == "\\") i += 2
    else if (c == "$" && !at("\047\"", C[i + 1])) { i = dollar(i, x); W[x] = "" }
    else if (c == "`") { i = btick(i, x); W[x] = "" }
    else i++
  }
  IN[x] = 0; W[x] = ""
}
function tok(i, d,   c, c2, j, k, e, t) {
  IN[d] = 0; W[d] = ""; FL[d] = 0; QT[d] = 0; BR[d] = 0; SK[d] = 0; SH[d] = 0; HDW[d] = 0; HDN[d] = 0; PAR[d] = 0; B[d] = ""
  while (i <= N) {
    c = C[i]
    if (c == "\\") {
      c2 = C[i + 1]
      if (c2 != "\n") { add(d, c2); QT[d] = 1 }
      i += 2; continue
    }
    if (c == "\047") {
      j = i + 1
      while (j <= N && C[j] != "\047") j++
      add(d, substr(src, i + 1, j - i - 1)); QT[d] = 1; i = j + 1; continue
    }
    if (c == "\"") { i = dq(i + 1, d); continue }
    if (c == "$") { i = dollar(i, d); continue }
    if (c == "`") { i = btick(i, d); continue }
    if (c == " " || c == "\t") { endw(d); i++; continue }
    if (c == "\n") {
      sep(d); i++
      for (k = 1; k <= HDN[d]; k++) {
        j = i; e = i
        while (i <= N) {
          e = i
          while (e <= N && C[e] != "\n") e++
          if (HDT[d, k] || e - i == length(HDQ[d, k])) {
            t = substr(src, i, e - i)
            if (HDT[d, k]) sub(/^\t+/, "", t)
            if (t == HDQ[d, k]) break
          }
          i = e + 1
        }
        if (SH[d]) Q[++QN] = substr(src, j, i - j)
        else if (HDU[d, k]) expand(j, i, d)
        i = e + 1
      }
      HDN[d] = 0; SH[d] = 0
      continue
    }
    if (c == "#" && !IN[d]) {
      while (i <= N && C[i] != "\n") i++
      continue
    }
    if (c == ";" || c == "|") { sep(d); i++; continue }
    if (c == "&") {
      if (C[i + 1] == ">") { endw(d); i++; continue }
      sep(d); i++; continue
    }
    if (c == "(") { sep(d); PAR[d]++; i++; continue }
    if (c == ")") {
      if (PAR[d] > 0) { PAR[d]--; sep(d); i++; continue }
      if (d > 0) { endw(d); return i + 1 }
      sep(d); i++; continue
    }
    if (c == "<" || c == ">") {
      if (C[i + 1] == "(") { add(d, c "("); mark(d, 2); i = nest(i + 2, d); continue }
      if (IN[d] && FL[d] == 0 && W[d] ~ /^[0-9]+$/) { IN[d] = 0; W[d] = "" } else endw(d)
      if (C[i] C[i + 1] C[i + 2] == "<<<") { i += 3; SK[d] = 2; put(d, "H\n"); continue }
      if (C[i] C[i + 1] C[i + 2] == "<<-") { i += 3; HDW[d] = 2; put(d, "H\n"); continue }
      if (C[i] C[i + 1] == "<<") { i += 2; HDW[d] = 1; put(d, "H\n"); continue }
      i++
      if (at("<>&|", C[i])) i++
      SK[d] = 1; continue
    }
    j = i + 1
    while (j <= N && !at(" \t\n\\\047\"$`;|&()<>", C[j])) j++
    t = substr(src, i, j - i)
    if (index(t, "{")) BR[d] = 1
    add(d, t); i = j
  }
  endw(d)
  return i
}
BEGIN { RS = "\001"; MAXD = 20 }
{ text = text (NR > 1 ? RS : "") $0 }
END {
  src = text; N = split(src, C, ""); tok(1, 0)
  for (q = 1; q <= QN; q++) { printf "S\n"; src = Q[q]; N = split(src, C, ""); tok(1, 0) }
  printf "S\n"
  for (q = 1; q <= XN; q++) printf "%sS\n", XP[q]
}
'
tokenize() { LC_ALL=C awk "$tokenizer"; }

parse() { toks=$(printf '%s' "$1" | tokenize) || block "$deep_msg"; }
decode() { printf '%s' "$1" | tr '\036' '\n'; }
joined() { local w s=''; for w in "$@"; do s="$s ${w#?}"; done; decode "${s# }"; }
abbrev() { [ ${#1} -gt 2 ] && case $2 in "$1"*) true ;; *) false ;; esac; }

nesting=0
check_string() {
  local line
  local -a words
  [ "$nesting" -lt 20 ] || block "$deep_msg"
  nesting=$((nesting + 1))
  parse "$1"
  words=()
  while IFS= read -r line; do
    if [ "$line" = S ]; then
      [ ${#words[@]} -eq 0 ] || check_simple "${words[@]}"
      words=()
    else
      words[${#words[@]}]=$line
    fi
  done <<<"$toks"
  nesting=$((nesting - 1))
}

# Leading NAME=value words in the command itself are remembered, so $g in
# g=git; $g push resolves. Inside a snapshot function body, $@, $* and $1..$9
# stand for the caller's words. An assignment that points git at other config
# (HOME, XDG_CONFIG_HOME, GIT_CONFIG*) or sets its identity (EMAIL) taints git
# in this command and in what it runs, or in the rest of the script when the
# assignment stands alone.
vars=''
git_env=''
check_simple() {
  local w name n i=0 stdin_literal='' config_env=$config_env
  local -a a
  a=()
  for w in "$@"; do
    if [ "$w" = H ]; then stdin_literal=1; continue; fi
    if [ -n "$in_fn" ]; then
      case $w in
        'V$@'|'V$*'|'V${@}'|'V${*}')
          for n in "${fn_args[@]}"; do a[${#a[@]}]=$n; done
          continue ;;
        'V$'[1-9]|'V${'[1-9]'}')
          n=${w//[!0-9]/}
          [ "$n" -gt ${#fn_args[@]} ] || a[${#a[@]}]=${fn_args[n-1]}
          continue ;;
      esac
    fi
    a[${#a[@]}]=$w
  done
  while [ $i -lt ${#a[@]} ]; do
    case ${a[i]} in
      W[A-Za-z_]*=*)
        w=${a[i]#?}
        name=${w%%=*}
        case $name in *[!A-Za-z0-9_]*) break ;; esac
        if [ -z "$in_fn" ]; then
          vars="$vars$nl$name ${w#*=}"
          case $name in HOME|XDG_CONFIG_HOME|GIT_CONFIG|GIT_CONFIG_GLOBAL|GIT_CONFIG_SYSTEM|EMAIL) config_env=1 ;; esac
        fi ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  if [ $i -lt ${#a[@]} ]; then
    run_cmd "${a[@]:i}"
  elif [ -n "$config_env" ]; then
    git_env=1
  fi
}

# Absolute path for a cd or git -C argument, relative to the tracked directory;
# fails for a path built from anything but $HOME.
path_of() {
  local p=${1#?}
  case $p in
    '~') p=$HOME ;;
    '~/'*) p=$HOME/${p#??} ;;
    '$HOME'|'${HOME}') p=$HOME ;;
    '$HOME/'*) p=$HOME/${p#'$HOME/'} ;;
    '${HOME}/'*) p=$HOME/${p#'${HOME}/'} ;;
    *) case $1 in W*) ;; *) return 1 ;; esac ;;
  esac
  case $p in /*) ;; *) p=$2/$p ;; esac
  printf '%s' "$p"
}

# cd in the command moves where a later git push runs; an unknown target falls
# back to the session's directory.
cur_dir=$base_dir
change_dir() {
  while [ $# -gt 0 ]; do
    case ${1#?} in -L|-P|-e|-@) shift ;; *) break ;; esac
  done
  if [ $# -eq 0 ]; then
    cur_dir=$HOME
  else
    cur_dir=$(path_of "$1" "$cur_dir") || cur_dir=$base_dir
  fi
}

var_words() {
  local name k v val='' found=''
  case $1 in
    '$'[A-Za-z_]*) name=${1#?} ;;
    '${'[A-Za-z_]*'}') name=${1#??}; name=${name%?} ;;
    *) return 1 ;;
  esac
  case $name in *[!A-Za-z0-9_]*) return 1 ;; esac
  while read -r k v; do
    if [ "$k" = "$name" ]; then val=$v; found=1; fi
  done <<<"$vars"
  [ -n "$found" ] || return 1
  vw=()
  set -f
  for v in $val; do vw[${#vw[@]}]="W$v"; done
  set +f
}

after_opts() {
  local with=" $1 " w
  shift
  while [ $# -gt 0 ]; do
    w=${1#?}
    case $w in
      --) shift; break ;;
      -?*) case $with in *" $w "*) shift ;; esac ;;
      *) break ;;
    esac
    shift
  done
  rest=("$@")
}

# Judges one simple command by its command word, unwrapping the wrappers that
# run another command (sudo, env, xargs, timeout...) and re-parsing the scripts
# that shells, eval, ssh, su, watch and find -exec run.
alias_stack=''
run_cmd() {
  local f=${1:0:1} w=${1#?} base
  local -a vw rest
  shift
  if [ "$f" != W ]; then
    if [ "$f" = V ] && [ -z "$in_fn" ] && var_words "$w"; then check_simple "${vw[@]}" "$@"; return 0; fi
    case $w in *[Gg][Ii][Tt]|*[Gg][Ii][Tt][\)\}\`]) check_git "$@" ;; esac
    return 0
  fi
  case $w in =?*) w=${w#=} ;; esac
  # bash 3.2 strips patterns in quadratic time, so a long word goes through awk.
  if [ ${#w} -lt 4096 ]; then
    base=${w##*/}
  else
    base=$(printf '%s' "$w" | awk 'BEGIN { RS = "\001" } { n = split($0, part, "/"); printf "%s", part[n] }')
  fi
  if [ "$base" != git ] && [ "$base" != gh ] && [ "$fn_depth" -lt 2 ]; then
    case $snap_names in
      *"|$w|"*) case $alias_stack in *"|$w|"*) ;; *) from_snapshot "$w" "$@"; return 0 ;; esac ;;
    esac
  fi
  case $base in
    git) check_git "$@" ;;
    git-?*) check_git "W${base#git-}" "$@" ;;
    gh) check_gh "$@" ;;
    bash|sh|zsh|dash|ksh) check_shell "$@" ;;
    eval) check_string "$(joined "$@")" ;;
    env) check_env "$@" ;;
    export|declare|typeset|local|readonly)
      for w in "$@"; do
        case "$in_fn$w" in
          W[A-Za-z_]*=*)
            w=${w#?}
            vars="$vars$nl${w%%=*} ${w#*=}"
            case ${w%%=*} in HOME|XDG_CONFIG_HOME|GIT_CONFIG|GIT_CONFIG_GLOBAL|GIT_CONFIG_SYSTEM|EMAIL) git_env=1 ;; esac ;;
        esac
      done ;;
    cd|pushd) [ -n "$in_fn" ] || change_dir "$@" ;;
    sudo) after_opts '-u -g -h -p -C -D -r -t -U -T' "$@"; check_simple "${rest[@]}" ;;
    doas) after_opts '-u -C' "$@"; check_simple "${rest[@]}" ;;
    nice) after_opts '-n' "$@"; check_simple "${rest[@]}" ;;
    timeout) after_opts '-s -k' "$@"; check_simple "${rest[@]:1}" ;;
    stdbuf) after_opts '-i -o -e' "$@"; check_simple "${rest[@]}" ;;
    caffeinate) after_opts '-t -w' "$@"; check_simple "${rest[@]}" ;;
    exec) after_opts '-a' "$@"; check_simple "${rest[@]}" ;;
    command)
      case " ${*#?} " in *' -v '*|*' -V '*) return 0 ;; esac
      after_opts '' "$@"; check_simple "${rest[@]}" ;;
    nohup|time|builtin|noglob|nocorrect|then|do|else|elif|if|while|until|'!'|'{')
      after_opts '' "$@"; check_simple "${rest[@]}" ;;
    xargs)
      after_opts '-I -n -L -P -s -d -E -a -J -R -S' "$@"
      xargs_fed=1
      check_simple "${rest[@]}"
      xargs_fed='' ;;
    watch) after_opts '-n' "$@"; check_string "$(joined "${rest[@]}")" ;;
    ssh)
      after_opts '-b -c -D -E -e -F -I -i -J -L -l -m -O -o -p -Q -R -S -W -w -B -P' "$@"
      [ ${#rest[@]} -lt 2 ] || check_string "$(joined "${rest[@]:1}")" ;;
    su)
      while [ $# -gt 0 ]; do
        case ${1#?} in
          -c|--command) check_string "$(joined "$2")"; return 0 ;;
          --command=*) w=${1#?}; check_string "$(decode "${w#--command=}")"; return 0 ;;
        esac
        shift
      done ;;
    find) check_find "$@" ;;
    python*|node|ruby|perl) check_interp "$@" ;;
  esac
}

# Function bodies are followed two calls deep (ggf, and the helper it calls)
# and once per name, since walking a whole library such as nvm would take
# seconds per command.
fn_depth=0
in_fn=''
from_snapshot() {
  local name=$1 def body w args='' next=$((fn_depth + 1))
  shift
  def=$(awk -v n="$name" "$snap_def" "$snap")
  case $def in
    A*)
      parse "${def#A}"
      body=${toks%%$nl*}
      for w in "$@"; do
        case $w in
          W*) args="$args $(printf '%q' "$(decode "${w#?}")")" ;;
          *) args="$args ${w#?}" ;;
        esac
      done
      local alias_stack="$alias_stack|$name|"
      check_string "$(decode "${body#?}")$args" ;;
    F*)
      case $seen_fns in *"|$name|"*) return 0 ;; esac
      seen_fns="$seen_fns|$name|"
      local in_fn=1 fn_depth=$next
      local -a fn_args
      fn_args=("$@")
      check_string "${def#F}" ;;
  esac
}

check_shell() {
  local w c=''
  while [ $# -gt 0 ]; do
    w=${1#?}
    case $w in
      -o|+o|-O|+O|--rcfile|--init-file) shift ;;
      --*) ;;
      [-+]*c*) c=1 ;;
      [-+]*) ;;
      *) [ -z "$c" ] || check_string "$(decode "$w")"; return 0 ;;
    esac
    shift
  done
}

check_env() {
  local w
  while [ $# -gt 0 ]; do
    w=${1#?}
    case $w in
      -S|--split-string) check_string "$(decode "${2#?}") $(joined "${@:3}")"; return 0 ;;
      -S?*) check_string "$(decode "${w#-S}") $(joined "${@:2}")"; return 0 ;;
      --split-string=*) check_string "$(decode "${w#*=}") $(joined "${@:2}")"; return 0 ;;
      -u|-C|-P|--unset|--chdir) shift ;;
      -|-?*) ;;
      *) break ;;
    esac
    shift
  done
  check_simple "$@"
}

check_find() {
  local w on=''
  local -a run
  for w in "$@"; do
    if [ -n "$on" ]; then
      case $w in
        'W;'|'W+') check_simple "${run[@]}"; on='' ;;
        *) run[${#run[@]}]=$w ;;
      esac
    else
      case $w in W-exec|W-execdir|W-ok|W-okdir) on=1; run=() ;; esac
    fi
  done
  [ -z "$on" ] || check_simple "${run[@]}"
}

# Interpreter code is not shell; only an argv-style git push list with a force
# token in it (subprocess.run(['git', 'push', '--force'])) is caught.
check_interp() {
  local code=''
  while [ $# -gt 0 ]; do
    case ${1#?} in -c|-e) code=${2#?}; break ;; esac
    shift
  done
  [ -n "$code" ] || return 0
  if printf '%s' "$code" | grep -qE "['\"]git['\"][[:space:]]*,[[:space:]]*['\"]push['\"]" &&
      printf '%s' "$code" | grep -qE "['\"](-[a-z0-9]*f[a-z0-9]*|--force[a-z-]*|--mirror|[+][^'\"]+)['\"]"; then
    block "$force_msg"
  fi
}

check_git() {
  local w sub git_dir=${git_dir:-$cur_dir}
  if [ -n "$config_env$git_env" ]; then
    block "Blocked: HOME, XDG_CONFIG_HOME, GIT_CONFIG* or EMAIL set for git changes the config or identity it uses. Run git with the normal environment."
  fi
  while [ $# -gt 0 ]; do
    w=${1#?}
    case $w in
      -c) check_config "$2"; shift ;;
      --config-env) check_config "$2" env; shift ;;
      --config-env=*) check_config "${1:0:1}${w#--config-env=}" env ;;
      -C) git_dir=$(path_of "$2" "$git_dir") || git_dir=$base_dir; shift ;;
      --git-dir|--work-tree|--namespace|--super-prefix|--attr-source) shift ;;
      -*) ;;
      *) break ;;
    esac
    shift
  done
  [ $# -gt 0 ] || return 0
  case $1 in
    W*) ;;
    *) block "Blocked: a git subcommand built from a variable or substitution cannot be inspected. Spell it out." ;;
  esac
  sub=${1#?}
  shift
  case $sub in
    push|send-pack) check_push "$sub" "$@" ;;
    commit|am) check_commit "$sub" "$@" ;;
    config) check_config_cmd "$@" ;;
    rebase) check_rebase "$@" ;;
    remote) check_remote "$@" ;;
    *) expand_alias "$sub" "$@" ;;
  esac
}

# git accepts any unique prefix of a long option (--forc, --autho), so long
# options are compared as abbreviations, cut to 64 characters first since no
# option is longer and bash 3.2 strips patterns from long words in quadratic
# time. Each push is recorded for the backstop as repo directory, remote and
# the refs it sends (refspec sources, --branches, --tags); a delete sends no
# commits.
push_jobs=''
check_push() {
  local sub=$1 w name rest opt prev='' remote='' refs='' del=''
  shift
  [ -n "$xargs_fed" ] && block "$opaque_msg"
  while [ $# -gt 0 ]; do
    case $1 in W*) ;; *) block "$opaque_msg" ;; esac
    w=${1#?}
    case $w in
      --repo=*) remote=${w#--repo=} ;;
      --?*)
        name=${w:0:64}; name=${name%%=*}
        for opt in --force --force-with-lease --force-if-includes --mirror; do
          abbrev "$name" "$opt" && block "$force_msg"
        done
        [ "$sub" = send-pack ] && abbrev "$name" --stdin && block "$opaque_msg"
        if abbrev "$name" --all || abbrev "$name" --branches; then refs="$refs --branches"; fi
        abbrev "$name" --tags && refs="$refs --tags"
        abbrev "$name" --delete && del=1 ;;
      -?*)
        rest=${w#-}
        while [ -n "$rest" ]; do
          case $rest in f*) block "$force_msg" ;; d*) del=1 ;; o*) break ;; esac
          rest=${rest#?}
        done ;;
      +*) block "$force_msg" ;;
      *)
        case $prev in
          -o|--push-option|--receive-pack|--exec) ;;
          --repo) remote=$w ;;
          *)
            if [ -z "$remote" ]; then
              remote=$w
            else
              case ${w%%:*} in
                ''|tag) ;;
                *'*'*) refs="$refs --branches" ;;
                *) refs="$refs ${w%%:*}" ;;
              esac
            fi ;;
        esac ;;
    esac
    prev=$w
    shift
  done
  [ -n "$del" ] || push_jobs="$push_jobs$nl$git_dir$us$remote$us$refs"
}

# commit -C/-c/--reuse-message/--reedit-message copy the source commit's author
# unless --reset-author is given.
check_commit() {
  local sub=$1 w name rest copy='' reset=''
  shift
  while [ $# -gt 0 ]; do
    w=${1#?}
    case $w in
      --) break ;;
      --?*)
        name=${w:0:64}; name=${name%%=*}
        abbrev "$name" --author && block "$identity_msg"
        if abbrev "$name" --reuse-message || abbrev "$name" --reedit-message; then copy=1; fi
        abbrev "$name" --reset-author && reset=1 ;;
      -?*)
        rest=${w#-}
        while [ -n "$rest" ]; do
          case $rest in
            [Cc]*) copy=1; break ;;
            [mFt]) shift; break ;;
            [mFtuS]*) break ;;
          esac
          rest=${rest#?}
        done ;;
    esac
    shift
  done
  if [ "$sub" = commit ] && [ -n "$copy" ] && [ -z "$reset" ]; then
    block "Blocked: commit -C/-c/--reuse-message/--reedit-message copies the other commit's author. Add --reset-author or write the message."
  fi
}

check_rebase() {
  local w
  while [ $# -gt 0 ]; do
    w=${1#?}
    case $w in
      -x|--exec|-[a-zA-Z]*x) check_string "$(decode "${2#?}")"; shift ;;
      --exec=*) check_string "$(decode "${w#--exec=}")" ;;
      -x?*) check_string "$(decode "${w#-x}")" ;;
    esac
    shift
  done
}

# remote add --mirror (bare or =push) makes every later push to that remote a
# force push; --mirror=fetch only shapes fetches.
check_remote() {
  local w name
  [ "$1" = Wadd ] || return 0
  shift
  while [ $# -gt 0 ]; do
    w=${1#?}
    case $w in
      -t|-m|--track|--master) shift ;;
      --?*)
        name=${w:0:64}; name=${name%%=*}
        if abbrev "$name" --mirror; then
          case $w in *=fetch) ;; *) block "$force_msg" ;; esac
        fi ;;
      -*) ;;
      *) break ;;
    esac
    shift
  done
}

check_config() {
  local kv=${1#?} key val=''
  key=$(printf '%s' "${kv%%=*}" | tr 'A-Z' 'a-z')
  case $kv in *=*) val=${kv#*=} ;; esac
  case $key in
    *'$'*|*'`'*)
      block "Blocked: a git config key built from a variable or substitution cannot be inspected. Spell it out." ;;
    user.name|user.email|author.name|author.email|committer.name|committer.email|include.path|includeif.*)
      block "$identity_msg" ;;
    remote.*.mirror)
      block "$force_msg" ;;
    remote.*.push)
      [ "$2" = env ] && block "$force_msg"
      case $val in *+*|*'$'*|*'`'*) block "$force_msg" ;; esac ;;
    alias.*)
      [ "$2" = env ] && block "Blocked: a git alias defined from the environment cannot be inspected. Spell it out."
      aliases="$aliases$nl$key $val" ;;
  esac
}

# A value after the key makes git config a write; a lone key, --get and friends
# are reads.
check_config_cmd() {
  local w read='' write=''
  local -a pos
  pos=()
  while [ $# -gt 0 ]; do
    w=${1#?}
    case $w in
      --get|--get-all|--get-regexp|--get-urlmatch|--get-color|--get-colorbool|-l|--list|\
--unset|--unset-all|--rename-section|--remove-section|-e|--edit) read=1 ;;
      --add|--replace-all) write=1 ;;
      -f|--file|--blob|--type|--default|--comment|--value) shift ;;
      -*) ;;
      *) pos[${#pos[@]}]=$1 ;;
    esac
    shift
  done
  case ${pos[0]#?} in
    set) write=1; pos=("${pos[@]:1}") ;;
    get|list|unset|rename-section|remove-section|edit) read=1 ;;
  esac
  [ -z "$read" ] || return 0
  [ -n "$write" ] || [ ${#pos[@]} -ge 2 ] || return 0
  check_config "${pos[0]}=${pos[1]#?}"
}

# $(cat <<'EOF' ... EOF) only repeats heredoc text, which the attribution scan
# has already read in the command itself.
literal_cat() {
  decode "$1" | awk '
    NR == 1 {
      if ($0 !~ /^\$\(cat[ \t]+<<-?[ \t]*(\047[^\047]+\047|"[^"]+")[ \t]*$/) { bad = 1; exit }
      d = $0; sub(/^[^\047"]*[\047"]/, "", d); sub(/[\047"][ \t]*$/, "", d); next
    }
    !done && $0 == d { done = 1; next }
    done && $0 !~ /^[ \t]*\)?[ \t]*$/ { bad = 1; exit }
    END { exit (bad || !done) }'
}

# A gh mutation is refused when its content cannot be read: a substitution
# other than cat of a quoted heredoc, a body file on stdin that no heredoc in
# the command supplies, or a file path built from variables. Body files are
# resolved like the shell would (~, $HOME, an earlier cd) and scanned.
check_gh() {
  local w v f mutation='' subst='' prev='' sync=''
  local -a files
  files=()
  for w in "$@"; do
    case $w in C*) literal_cat "${w#?}" || subst=1 ;; esac
    v=${w#?}
    # gh repo sync --force overwrites the target branch like a force push.
    [ "$prev $v" != 'repo sync' ] || sync=1
    case "$sync$v" in 1--force|1--force=true) block "$force_msg" ;; esac
    case $v in
      create|edit|comment|review|merge|close|reopen|--body*|--notes*|--title*|--field*|--raw-field*|--input*|--method*|-[FfXx]*)
        mutation=1 ;;
    esac
    case $prev in
      --body-file|--notes-file|--input) files[${#files[@]}]=$w ;;
      -F|--field)
        case $v in
          *=@*) files[${#files[@]}]="${w:0:1}${v#*=@}" ;;
          *=*) ;;
          *) files[${#files[@]}]=$w ;;
        esac ;;
    esac
    case $v in
      --body-file=*|--notes-file=*|--input=*) files[${#files[@]}]="${w:0:1}${v#*=}" ;;
      --field=*=@*) files[${#files[@]}]="${w:0:1}${v#*=@}" ;;
    esac
    prev=$v
  done
  [ -n "$mutation" ] || return 0
  if [ -n "$subst" ]; then
    block "Blocked: outbound GitHub content built from command substitution cannot be inspected. Expand it into a literal string or a file first."
  fi
  for w in "${files[@]}"; do
    if [ "$w" = W- ]; then
      [ -n "$stdin_literal" ] ||
        block "Blocked: GitHub content read from stdin cannot be inspected. Pass a file, or a heredoc in the same command."
      continue
    fi
    f=$(path_of "$w" "$cur_dir") ||
      block "Blocked: a GitHub body file named through a variable cannot be inspected. Spell out the path."
    if [ -f "$f" ] && grep -qiE "$markers" "$f"; then
      block "Blocked: a file passed to an outbound command contains tool attribution: $f. Strip it from that file before sending."
    fi
  done
}

# git ignores an alias that shadows a builtin, so this only runs for names the
# checks above do not handle. Alias names are case-insensitive.
alias_depth=0
expand_alias() {
  local k v val='' found='' line
  local -a words
  shopt -s nocasematch
  while read -r k v; do
    if [[ $k == "alias.$1" ]]; then val=$v; found=1; fi
  done <<<"$aliases"
  shopt -u nocasematch
  [ -n "$found" ] && [ "$alias_depth" -lt 10 ] || return 0
  alias_depth=$((alias_depth + 1))
  shift
  case $val in
    '!'*) check_string "${val#!} ${*#?}" ;;
    *)
      parse "$val"
      words=()
      while IFS= read -r line; do
        [ "$line" = S ] || words[${#words[@]}]=$line
      done <<<"$toks"
      check_git "${words[@]}" "$@" ;;
  esac
  alias_depth=$((alias_depth - 1))
}

xargs_fed=''
seen_fns=''
check_string "$cmd"

# Inline attribution in a command that can leave the machine. Match the
# subcommand after any git global flags (--no-pager, -c, --git-dir), and treat
# aliases that expand to an outbound verb (ci = commit) the same.
verbs="commit|push|tag|notes|am|apply|send-email|cherry-pick|rebase|revert${alias_outbound}"
outbound="git[^;&|]*[[:space:]]($verbs)([[:space:]]|\$)|gh |curl |wget |git-filter"
if has_cmd "$outbound" && has_cmd "$markers"; then
  block "Blocked: this command carries tool attribution text. Remove it entirely - do not rephrase, encode, or write it to a file. (Auditing history is fine: read-only git log/show/grep are allowed.)"
fi

# Files fed to outbound commands (gh --body-file, -F body=@x, curl -d @x):
# Bash-written files never reach the Write scanner, so scan them here.
# Quote-aware so paths with spaces are still inspected.
if has_cmd 'gh |curl |wget '; then
  opts='--body-file|--notes-file|--raw-field|--field|--file|--input|-F'
  opt_files=$(printf '%s\n' "$cmd" \
    | grep -oE -- "($opts)([= ][[:space:]]*|[A-Za-z_-]*=)(\"[^\"]*\"|'[^']*'|[^\"'[:space:]]+)" \
    | sed -E "s/^($opts)([= ][[:space:]]*|[A-Za-z_-]*=)//")
  at_files=$(printf '%s\n' "$cmd" | grep -oE -- "@(\"[^\"]*\"|'[^']*'|[^\"'[:space:]]+)")
  bad=$(printf '%s\n%s\n' "$opt_files" "$at_files" | while IFS= read -r bf; do
    [ -n "$bf" ] || continue
    case "$bf" in (*=@*) bf=${bf#*=@} ;; esac
    bf=${bf#@}; bf=${bf#\"}; bf=${bf%\"}; bf=${bf#\'}; bf=${bf%\'}; bf=${bf#@}
    [ -f "$bf" ] || continue
    if grep -qiE "$markers" "$bf"; then printf '%s\n' "$bf"; break; fi
  done)
  if [ -n "$bad" ]; then
    block "Blocked: a file passed to an outbound command contains tool attribution: $bad. Strip it from that file before sending."
  fi
fi

# Commits already on a network remote are someone's published history, so the
# push scan skips them. A local path, file:// or loopback remote does not
# count: an agent could create one and fetch forged commits from it.
network_remotes() {
  local key url name host
  exclude=''
  while read -r key url; do
    name=${key#remote.}
    name=${name%.url}
    case $url in
      /*|.*|~*|file:*|*::*) continue ;;
      *://*)
        host=${url#*://}
        host=${host%%/*}
        host=${host##*@} ;;
      *\[*\]:*)
        host=${url#*\[}
        host="[${host%%\]*}]" ;;
      *:*)
        host=${url%%:*}
        case $host in */*) continue ;; esac
        host=${host##*@} ;;
      *) continue ;;
    esac
    case $host in
      \[*) host=${host#\[}; host=${host%%\]*} ;;
      *) host=${host%%:*} ;;
    esac
    host=$(printf '%s' "$host" | tr 'A-Z' 'a-z')
    case $host in
      ''|localhost|localhost.|127.*|::1|0:0:0:0:0:0:0:1|0.0.0.0) continue ;;
    esac
    exclude="$exclude --remotes=$name"
  done <<EOF
$(inert_git -C "$1" config --get-regexp '^remote\..*\.url$' 2>/dev/null)
EOF
}

# Push-time backstop, for each push the parser found. The target remote must
# not be set up to force (mirror, + refspec), and the commits the push sends
# (its refs, or per push.default the current branch, minus what any network
# remote already has) must carry no attribution in messages or added lines and
# no identity but the configured one, however they got there. Content scanning
# skips the policy files that legitimately quote markers, and skips this
# dotfiles repo, whose tracked content contains them by design.
check_job() {
  local dir=$1 remote=$2 refs=$3 repo branch r revs='' exclude log me_name me_email other
  repo=$(inert_git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || return 0
  branch=$(inert_git -C "$repo" symbolic-ref --short -q HEAD 2>/dev/null)
  if [ -z "$remote" ]; then
    remote=$(inert_git -C "$repo" config "branch.$branch.pushRemote" 2>/dev/null ||
      inert_git -C "$repo" config remote.pushDefault 2>/dev/null ||
      inert_git -C "$repo" config "branch.$branch.remote" 2>/dev/null ||
      echo origin)
  fi
  if [ "$(inert_git -C "$repo" config --type=bool "remote.$remote.mirror" 2>/dev/null)" = true ] ||
      inert_git -C "$repo" config --get-all "remote.$remote.push" 2>/dev/null | grep -q '^+'; then
    block "Blocked: remote $remote is set up to force push (remote.$remote.mirror or a + refspec in remote.$remote.push). Remove that config before pushing."
  fi
  if [ -z "$refs" ]; then
    case $(inert_git -C "$repo" config push.default) in
      nothing) return 0 ;;
      matching) refs=--branches ;;
      *) refs=HEAD ;;
    esac
    if inert_git -C "$repo" config --get-all "remote.$remote.push" >/dev/null 2>&1; then refs=--branches; fi
  fi
  # A ref or log that git cannot read (missing objects, a typo) would scan as
  # empty, so any failure refuses the push instead of passing it unchecked.
  set -f
  for r in $refs; do
    case $r in
      --*) ;;
      *) inert_git -C "$repo" rev-parse -q --verify "$r^{commit}" >/dev/null 2>&1 || block "$uninspectable_msg" ;;
    esac
    revs="$revs $r"
  done
  network_remotes "$repo"
  log=$(inert_git -C "$repo" log $revs --not $exclude --format='%B' 2>/dev/null) || block "$uninspectable_msg"
  if printf '%s' "$log" | grep -qiE "$markers"; then
    block "Blocked: a commit in this push carries tool attribution in its message. Find it: git log$revs --not $exclude --format='%h %s'; rebase/amend to strip the trailer before pushing."
  fi
  me_name=$(inert_git -C "$repo" config user.name)
  me_email=$(inert_git -C "$repo" config user.email)
  if [ -n "$me_name" ] && [ -n "$me_email" ]; then
    log=$(inert_git -C "$repo" log $revs --not $exclude --format='%an <%ae>%n%cn <%ce>' 2>/dev/null) ||
      block "$uninspectable_msg"
    other=$(printf '%s\n' "$log" | grep -vxF -- "$me_name <$me_email>" | head -1)
    if [ -n "$other" ]; then
      block "Blocked: a commit in this push carries the identity $other, not the configured $me_name <$me_email>. Find it: git log$revs --not $exclude --format='%h %an <%ae> %cn <%ce>'."
    fi
  fi
  if [ "$(cd -P "$repo" 2>/dev/null && pwd -P)" != "$self_repo" ]; then
    log=$(inert_git -C "$repo" log $revs --not $exclude --format= -p --no-textconv --no-ext-diff -- . \
        ':(exclude)*CLAUDE.md' ':(exclude)*CLAUDE.local.md' ':(exclude)*AGENTS.md' \
        ':(exclude)*.claude/*' ':(exclude)*.codex/*' 2>/dev/null) || block "$uninspectable_msg"
    if printf '%s\n' "$log" | awk '/^diff --git /{h=1; next} /^@@/{h=0; next} !h && /^\+/' | grep -qiE "$markers"; then
      block "Blocked: a commit in this push adds tool attribution to file content. Find it: git log$revs --not $exclude -p, then amend it out before pushing."
    fi
  fi
  set +f
}

while IFS="$us" read -r job_dir job_remote job_refs; do
  [ -z "$job_dir" ] || check_job "$job_dir" "$job_remote" "$job_refs"
done <<JOBS
$push_jobs
JOBS

exit 0
