#!/usr/bin/env bash
#
# Offline test suite for gh-batch. No network and no GitHub account are
# needed: bare repositories in a sandbox play the servers, their clones play
# two machines, and a stub gh answers with canned lists.
#
# Author: Dr. Denys Dutykh (Mathematics Department, Khalifa University of
#         Science and Technology, Abu Dhabi, UAE).
#
# Usage: tests/run-tests.sh [name-filter]

set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
GB="$ROOT/gh-batch"
FILTER="${1:-}"
PASS=0; FAIL=0; SKIP=0
FAILED_NAMES=""
TAB=$(printf '\t')
nl=$(printf '\n_'); nl=${nl%_}

SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/gh-batch-tests.XXXXXX")
SANDBOX=$(cd "$SANDBOX" && pwd -P)
trap 'rm -rf "$SANDBOX"' EXIT

# Settings of the person running the tests must not leak in.
for var in $(env | sed -n 's/^\(GH_BATCH_[A-Z_]*\)=.*/\1/p'); do
    unset "$var"
done
for var in $(git rev-parse --local-env-vars 2>/dev/null); do
    unset "$var"
done
unset GIT_SSH_COMMAND GIT_SSH SSH_ASKPASS GIT_ASKPASS NO_COLOR COLUMNS 2>/dev/null || true
export HOME="$SANDBOX/home"
export XDG_CONFIG_HOME="$SANDBOX/home/.config"
export XDG_STATE_HOME="$SANDBOX/home/.local/state"
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="Test Author"
export GIT_AUTHOR_EMAIL="author@example.org"
export GIT_COMMITTER_NAME="Test Author"
export GIT_COMMITTER_EMAIL="author@example.org"
export GIT_TERMINAL_PROMPT=0
export LC_ALL=C
export TZ=UTC
# The stub gh answers in place of the GitHub CLI.
export PATH="$ROOT/tests/stub:$PATH"
mkdir -p "$HOME"

N=0
WORLD=""; SRV=""; A=""; B=""
OUTPUT=""
RC=0
BG_PID=""

# ---------------------------------------------------------------------------
# The sandbox: servers, machines, commits
# ---------------------------------------------------------------------------

base_config() {
    rm -f "$HOME/.gitconfig"
    git config --global user.name "Test Author"
    git config --global user.email "author@example.org"
    git config --global init.defaultBranch main
    git config --global advice.detachedHead false
    git config --global protocol.file.allow always
}

world() {
    # A fresh world for one case: servers in $SRV, the workspace of machine
    # A in $A, the one of machine B in $B.
    N=$((N + 1))
    WORLD="$SANDBOX/w$N"
    SRV="$WORLD/srv"; A="$WORLD/a"; B="$WORLD/b"
    mkdir -p "$SRV" "$A" "$B"
    export GH_BATCH_STATE_DIR="$WORLD/state"
    export GH_STUB_DIR="$WORLD/gh"
    mkdir -p "$GH_STUB_DIR"
    unset GIT_SSH_COMMAND GH_BATCH_ROOT GH_BATCH_ISOLATE GH_BATCH_HIDE GH_BATCH_TTY GIT_TEST_ASSUME_DIFFERENT_OWNER 2>/dev/null || true
    base_config
}

server() {
    # server NAME: a bare repository with one commit on main.
    local name="$1" seed="$WORLD/seed"
    git init -q --bare "$SRV/$name.git"
    git -C "$SRV/$name.git" symbolic-ref HEAD refs/heads/main
    rm -rf "$seed"
    git init -q "$seed"
    printf 'first line\n' > "$seed/readme.txt"
    git -C "$seed" add readme.txt
    # The first commit is dated in the past, so that "today" holds only what
    # a test does.
    GIT_AUTHOR_DATE="2021-06-01T12:00:00" GIT_COMMITTER_DATE="2021-06-01T12:00:00" \
        git -C "$seed" commit -q -m "Start $name"
    git -C "$seed" push -q "$SRV/$name.git" HEAD:refs/heads/main
    rm -rf "$seed"
}

clone_to() {
    # clone_to MACHINE NAME [FOLDER]
    git clone -q "$SRV/$2.git" "$1/${3:-$2}"
}

repo() {
    # repo NAME: a server and its clone on each machine.
    server "$1"
    clone_to "$A" "$1"
    clone_to "$B" "$1"
}

commit() {
    # commit DIR FILE TEXT [MESSAGE]
    mkdir -p "$(dirname "$1/$2")"
    printf '%s\n' "$3" > "$1/$2"
    git -C "$1" add -- "$2"
    git -C "$1" commit -q -m "${4:-Change $2}"
}

publish() {
    git -C "$1" push -q origin HEAD
}

head_of() { git -C "$1" rev-parse HEAD; }

state_of() {
    # Everything that must stay identical when a repository is said to be
    # untouched: commit, branch, staging area, references, stashes, files.
    (
        cd "$1" || exit 1
        git rev-parse HEAD 2>/dev/null
        git symbolic-ref -q HEAD
        git status --porcelain=v1 --untracked-files=all
        git ls-files -s
        git for-each-ref --format='%(refname) %(objectname)' refs/heads refs/tags
        git stash list
        find . -path ./.git -prune -o -type f -print | sort | while IFS= read -r f; do
            cksum "$f"
        done
    )
}

remember() {
    # remember NAME...: keep the state of these repositories of machine A.
    local r
    for r in "$@"; do
        state_of "$A/$r" > "$WORLD/before.$r"
    done
}

untouched() {
    # untouched NAME... -> 0 when each is exactly as "remember" saw it
    local r
    for r in "$@"; do
        [ "$(state_of "$A/$r")" = "$(cat "$WORLD/before.$r")" ] || return 1
    done
    return 0
}

entries() {
    # entries DIR -> the names in DIR, the hidden ones too, on one line
    local e out=""
    for e in "$1"/* "$1"/.[!.]*; do
        [ -e "$e" ] || [ -L "$e" ] || continue
        out="$out${e##*/} "
    done
    printf '%s' "$out"
}

operation_in_progress() {
    [ -d "$1/.git/rebase-merge" ] || [ -d "$1/.git/rebase-apply" ] || [ -f "$1/.git/MERGE_HEAD" ]
}

backups() {
    # backups DIR -> the backup references of a repository, one per line:
    # the commit, a space, the name
    git -C "$1" for-each-ref --format='%(objectname) %(refname)' refs/gh-batch
}

restore_command() {
    # restore_command -> the command that the last report gave to restore
    printf '%s\n' "$OUTPUT" | sed -n 's/^ *to restore: //p'
}

backup_of() {
    # backup_of DIR COMMIT -> 0 when DIR holds one backup reference, named
    # after the branch main and the date and time, and it keeps COMMIT. The
    # pattern is matched here, not inside a command substitution, where the
    # bash 3.2 of macOS misreads the parenthesis of a case.
    local list
    list=$(backups "$1")
    [ -n "$list" ] && [ "$(printf '%s\n' "$list" | wc -l | tr -d ' ')" = 1 ] || return 1
    case "$list" in
        "$2 refs/gh-batch/before-reset/main/"[0-9]*-[0-9]*) return 0 ;;
    esac
    return 1
}

kept_file() {
    # kept_file DIR PATH -> what the kept folders of DIR hold at PATH, the
    # copy that made way for the version of the server
    local f
    for f in "$1"/.git/gh-batch/kept/*/"$2"; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        cat "$f"
        return 0
    done
    return 1
}

kept_count() {
    # kept_count DIR -> the number of entries in the kept folders of DIR
    local n=0 f
    for f in "$1"/.git/gh-batch/kept/*/* "$1"/.git/gh-batch/kept/*/.[!.]*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        n=$((n + 1))
    done
    printf '%s' "$n"
}

git_at_least() {
    # git_at_least MAJOR MINOR -> 0 when the git of the machine is as new
    local v major minor
    v=$(git version); v=${v#git version }
    major=${v%%.*}; v=${v#*.}; minor=${v%%.*}
    [ "$major" -gt "$1" ] || { [ "$major" -eq "$1" ] && [ "$minor" -ge "$2" ]; }
}

# ---------------------------------------------------------------------------
# Running the tool and reading its answer
# ---------------------------------------------------------------------------

gb() {
    OUTPUT=$("$GB" "$@" 2>&1)
    RC=$?
    return 0
}

asked() {
    # asked ANSWERS ARGS...: the tool with somebody at the keyboard, who
    # types the lines of ANSWERS, written as printf reads them.
    local answers="$1"
    shift
    printf '%b' "$answers" > "$WORLD/answers"
    OUTPUT=$(GH_BATCH_TTY=1 "$GB" "$@" 2>&1 < "$WORLD/answers")
    RC=$?
    return 0
}

st() {
    # st NAME -> the state reported for $A/NAME in a --porcelain output
    local line
    while IFS= read -r line; do
        case "$line" in
            *"$TAB$A/$1$TAB"*) printf '%s' "${line%%"$TAB"*}"; return 0 ;;
        esac
    done <<EOF
$OUTPUT
EOF
    return 0
}

msg() {
    # msg NAME -> the message reported for $A/NAME in a --porcelain output
    local line
    while IFS= read -r line; do
        case "$line" in
            *"$TAB$A/$1$TAB"*) printf '%s' "${line##*"$TAB"}"; return 0 ;;
        esac
    done <<EOF
$OUTPUT
EOF
    return 0
}

start_bg() {
    # start_bg ARGS...: the tool in a process group of its own, as a
    # terminal would run it, so that a signal can be sent to the group.
    set -m
    "$GB" "$@" > "$WORLD/bg.out" 2>&1 &
    BG_PID=$!
    set +m
}

wait_bg() {
    # wait_bg SECONDS -> 0 when the tool ended in time (RC and OUTPUT set)
    local limit="$1" n=0
    while kill -0 "$BG_PID" 2>/dev/null; do
        n=$((n + 1))
        if [ "$n" -gt $((limit * 10)) ]; then
            kill -KILL -- "-$BG_PID" 2>/dev/null
            wait "$BG_PID" 2>/dev/null
            RC=999
            OUTPUT=$(cat "$WORLD/bg.out" 2>/dev/null)
            return 1
        fi
        sleep 0.1
    done
    wait "$BG_PID" 2>/dev/null
    RC=$?
    OUTPUT=$(cat "$WORLD/bg.out" 2>/dev/null)
    return 0
}

ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_NAMES="$FAILED_NAMES
  - $1"; printf '  FAIL %s\n     %s\n' "$1" "$2"; }

check() {
    # check NAME EXPLANATION STATUS
    if [ "$3" -eq 0 ]; then ok "$1"; else bad "$1" "$2"; fi
}

# A pattern, not 'printf | grep -q': grep stops reading at the first match,
# and under pipefail the cut pipe would turn a match into a failure.
contains() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }

describe() {
    case "$FILTER" in
        "") return 0 ;;
        *) case "$1" in *"$FILTER"*) return 0 ;; *) SKIP=$((SKIP+1)); return 1 ;; esac ;;
    esac
}

# ---------------------------------------------------------------------------

printf 'gh-batch test suite\n\n'

# --- command line ----------------------------------------------------------
if describe "cli: version, help and usage errors"; then
    world
    gb --version
    check "cli: --version prints the name and a number" "got: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "gh-batch 1." && echo 0 || echo 1 )"
    gb help
    check "cli: help lists the commands" "got rc=$RC" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "COMMANDS" && contains "$OUTPUT" "pull" && echo 0 || echo 1 )"
    gb help pull
    check "cli: help of one command" "got rc=$RC" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "fast-forward" && echo 0 || echo 1 )"
    gb nosuchcommand
    check "cli: an unknown command is a usage error" "got rc=$RC" "$( [ "$RC" -eq 2 ] && echo 0 || echo 1 )"
    gb pull --nosuchoption
    check "cli: an unknown option is a usage error" "got rc=$RC" "$( [ "$RC" -eq 2 ] && echo 0 || echo 1 )"
    gb pull --jobs zero "$A"
    check "cli: a bad number of jobs is a usage error" "got rc=$RC" "$( [ "$RC" -eq 2 ] && echo 0 || echo 1 )"
    gb pull "$WORLD/missing"
    check "cli: a missing folder is a usage error" "got rc=$RC: $OUTPUT" "$( [ "$RC" -eq 2 ] && echo 0 || echo 1 )"
    gb pull "$A"
    check "cli: an empty folder is no error" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "no git repository" && echo 0 || echo 1 )"
fi

# --- discovery -------------------------------------------------------------
if describe "discovery: depth, nesting, hidden folders, duplicates"; then
    world
    server one
    clone_to "$A" one
    mkdir -p "$A/group" "$A/deep/er" "$A/too/deep/for" "$A/.hidden/inside"
    clone_to "$A" one "group/two"
    clone_to "$A" one "deep/er/three"
    clone_to "$A" one "too/deep/for/four"
    clone_to "$A" one ".dot"
    clone_to "$A" one ".hidden/inside/five"
    clone_to "$A" one "one/nested"
    mkdir -p "$A/node_modules"
    clone_to "$A" one "node_modules/six"
    mkdir -p "$A/plain"
    : > "$A/plain/.git"
    ln -s "$A/one" "$A/zlink"
    gb list "$A"
    expected="deep/er/three
group/two
one
.dot"
    check "discovery: three levels, no nesting, hidden repository kept, link dropped" "got: $OUTPUT" \
        "$( [ "$(printf '%s\n' "$OUTPUT" | sort)" = "$(printf '%s\n' "$expected" plain | sort)" ] && echo 0 || echo 1 )"
    gb status --porcelain -v "$A"
    check "discovery: a stray .git file is not a repository" "got: $OUTPUT" \
        "$( [ -z "$(st plain)" ] && [ -n "$(st one)" ] && [ "$(st .dot)" = "clean" ] && echo 0 || echo 1 )"
    gb list --depth 4 "$A"
    check "discovery: --depth reaches deeper" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "too/deep/for/four" && echo 0 || echo 1 )"
    gb list --only 'gr*' "$A"
    check "discovery: --only keeps the matching names" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "group/two" ] && echo 0 || echo 1 )"
    gb list --except 'one' --except '.dot' --except plain "$A"
    check "discovery: --except leaves names out" "got: $OUTPUT" \
        "$( [ "$(printf '%s\n' "$OUTPUT" | sort | tr '\n' ' ')" = "deep/er/three group/two " ] && echo 0 || echo 1 )"
    gb list "$A/one"
    check "discovery: a folder that is a repository is taken alone" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "one" ] && echo 0 || echo 1 )"
    gb list --absolute --only one "$A"
    check "discovery: --absolute prints full paths" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "$A/one" ] && echo 0 || echo 1 )"
fi

if describe "discovery: settings choose the folder"; then
    world
    repo alpha
    git config --global gh-batch.root "$A"
    OUTPUT=$(cd "$WORLD" && "$GB" list 2>&1)
    check "discovery: gh-batch.root is the default folder" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "alpha" ] && echo 0 || echo 1 )"
    git config --global gh-batch.exclude 'al*'
    OUTPUT=$(cd "$WORLD" && "$GB" list 2>&1)
    check "discovery: gh-batch.exclude leaves names out" "got: $OUTPUT" \
        "$( [ -z "$OUTPUT" ] && echo 0 || echo 1 )"
    git config --global --unset gh-batch.exclude
    OUTPUT=$(cd "$WORLD" && GH_BATCH_ROOT="$B" "$GB" list --absolute 2>&1)
    check "discovery: GH_BATCH_ROOT wins over the setting" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "$B/alpha" ] && echo 0 || echo 1 )"
    git -C "$A/alpha" config gh-batch.skip true
    gb pull --porcelain "$A"
    check "discovery: gh-batch.skip sets a repository aside" "got: $OUTPUT" \
        "$( [ "$(st alpha)" = "skipped" ] && [ "$RC" -eq 0 ] && echo 0 || echo 1 )"
fi

if describe "discovery: odd names and an inherited GIT_DIR"; then
    world
    server odd
    clone_to "$A" odd "with space"
    clone_to "$A" odd "-dash"
    clone_to "$A" odd "plain"
    commit "$B" x y z 2>/dev/null || true
    clone_to "$B" odd
    commit "$B/odd" new.txt "new" "Add new"
    publish "$B/odd"
    OUTPUT=$(GIT_DIR="$A/plain/.git" "$GB" pull --porcelain "$A" 2>&1); RC=$?
    check "discovery: names with a space or a leading dash are updated, GIT_DIR is ignored" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(st "with space")" = "updated" ] && [ "$(st "-dash")" = "updated" ] && [ "$(st plain)" = "updated" ] && echo 0 || echo 1 )"
fi

gb_in() {
    # gb_in DIR ARGS...: the tool typed in the folder DIR
    local dir="$1"
    shift
    OUTPUT=$(cd "$dir" && "$GB" "$@" 2>&1)
    RC=$?
    return 0
}

asked_in() {
    # asked_in DIR ANSWERS ARGS...: the same, with somebody at the keyboard
    local dir="$1" answers="$2"
    shift 2
    printf '%b' "$answers" > "$WORLD/answers"
    OUTPUT=$(cd "$dir" && GH_BATCH_TTY=1 "$GB" "$@" 2>&1 < "$WORLD/answers")
    RC=$?
    return 0
}

if describe "discovery: names of repositories, from any folder"; then
    world
    repo alpha
    repo beta
    server gamma
    server delta
    server notes
    mkdir -p "$A/group" "$A/drafts" "$WORLD/here/beta"
    clone_to "$A" gamma "group/gamma"
    clone_to "$A" delta "group/delta"
    clone_to "$A" notes "paper-notes"
    printf 'idea\n' > "$A/drafts/idea.txt"
    git config --global gh-batch.root "$A"
    here="$WORLD/here"
    gb_in "$here" list alpha group/gamma
    check "names: two names, from a folder outside the root, in the order typed" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$OUTPUT" = "alpha
group/gamma" ] && echo 0 || echo 1 )"
    gb_in "$here" list delta
    check "names: the last part of a longer name" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "group/delta" ] && echo 0 || echo 1 )"
    gb_in "$here" list group
    check "names: a folder of the root takes the repositories it holds" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "group/delta
group/gamma" ] && echo 0 || echo 1 )"
    gb_in "$here" list 'paper-*'
    check "names: the wildcards of --only" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "paper-notes" ] && echo 0 || echo 1 )"
    gb_in "$here" list alpha/ alpha "$A/alpha"
    check "names: a repository named twice, by name and by path, is taken once" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "alpha" ] && echo 0 || echo 1 )"
    gb_in "$here" list --absolute "$B" alpha
    check "names: a folder and a name on one line" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "$B/alpha
$B/beta
$A/alpha" ] && echo 0 || echo 1 )"
    gb_in "$here" list --absolute beta
    check "names: a folder of that name here wins over the name" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -z "$OUTPUT" ] && echo 0 || echo 1 )"
    gb_in "$WORLD" list --absolute beta
    check "names: without such a folder here, the name is looked up" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "$A/beta" ] && echo 0 || echo 1 )"
    gb_in "$here" list alpah
    check "names: a misspelt name is a usage error that says where it was looked for" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "alpah is neither a folder here nor the name of a repository under $A" && contains "$OUTPUT" "gh-batch list prints the names" && echo 0 || echo 1 )"
    gb_in "$here" list notes
    check "names: a part of a name is suggested, never taken" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "the names that contain it: paper-notes" && echo 0 || echo 1 )"
    commit "$B/alpha" news.txt "news" "News"
    publish "$B/alpha"
    s_a=$(state_of "$A/alpha")
    gb_in "$here" pull alpha alpah
    check "names: one misspelt name stops the run before anything is done" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && [ "$(state_of "$A/alpha")" = "$s_a" ] && echo 0 || echo 1 )"
    OUTPUT=$(cd "$here" && GH_BATCH_ROOT="$B" "$GB" list --absolute alpha 2>&1)
    check "names: GH_BATCH_ROOT wins over the setting" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "$B/alpha" ] && echo 0 || echo 1 )"
    gb_in "$here" status alpha gamma
    check "names: the report says where the names were found" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "gh-batch status: 2 repositories under $A" && echo 0 || echo 1 )"
    gb_in "$here" exec --in gamma -- pwd
    check "names: exec takes a name with --in" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "$A/group/gamma" && ! contains "$OUTPUT" "$A/alpha" && echo 0 || echo 1 )"
    gb_in "$here" doctor --offline
    around=$OUTPUT
    gb_in "$here" doctor --offline alpha
    check "names: doctor looks around the folders named, not around the root of a name" "got: $OUTPUT" \
        "$( contains "$around" "drafts holds no git repository" && ! contains "$OUTPUT" "drafts" && echo 0 || echo 1 )"
    srv_b=$(git -C "$SRV/beta.git" rev-parse main)
    printf 'mine\n' >> "$A/alpha/readme.txt"
    printf 'theirs\n' >> "$A/beta/readme.txt"
    s_b=$(state_of "$A/beta")
    asked_in "$here" '\nY\n' commit push --diverged rebase alpha
    check "names: commit push of one name commits and pushes it, and only it" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(git -C "$A/alpha" log -1 --format=%s)" = "A Regular Commit to Synchronise" ] && [ "$(git -C "$SRV/alpha.git" rev-parse main)" = "$(head_of "$A/alpha")" ] && [ "$(state_of "$A/beta")" = "$s_b" ] && [ "$(git -C "$SRV/beta.git" rev-parse main)" = "$srv_b" ] && echo 0 || echo 1 )"
    git config --global --unset gh-batch.root
    gb_in "$A" list delta
    check "names: without a root, a name is looked up under the current folder" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "group/delta" ] && echo 0 || echo 1 )"
fi

# --- status ----------------------------------------------------------------
if describe "status: what is pending"; then
    world
    repo clean
    repo edited
    repo ahead
    repo stashed
    repo midmerge
    printf 'changed\n' >> "$A/edited/readme.txt"
    printf 'new\n' > "$A/edited/extra file.txt"
    commit "$A/ahead" a.txt "a" "Local work"
    printf 'wip\n' >> "$A/stashed/readme.txt"
    git -C "$A/stashed" stash -q
    commit "$A/midmerge" readme.txt "mine" "Mine"
    git -C "$A/midmerge" checkout -q -b side HEAD~1
    commit "$A/midmerge" readme.txt "theirs" "Theirs"
    git -C "$A/midmerge" checkout -q main
    git -C "$A/midmerge" merge -q side >/dev/null 2>&1
    git init -q "$A/lonely"
    commit "$A/lonely" f.txt "f" "Alone"
    before=$(state_of "$A/edited")
    gb status --porcelain "$A"
    check "status: clean, pending, ahead, stash, local only" "got: $OUTPUT" \
        "$( [ "$(st clean)" = "clean" ] && [ "$(st edited)" = "pending" ] && [ "$(st ahead)" = "ahead" ] && [ "$(st lonely)" = "localonly" ] && [ "$(st stashed)" = "stash" ] && contains "$(msg stashed)" "1 stash" && echo 0 || echo 1 )"
    check "status: the counts of pending files" "got: $(msg edited)" \
        "$( contains "$(msg edited)" "1 changed, 1 new" && echo 0 || echo 1 )"
    check "status: an unfinished merge needs the user" "got rc=$RC, $(st midmerge)" \
        "$( [ "$(st midmerge)" = "unfinished" ] && [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
    check "status: nothing is changed by looking" "the repository changed" \
        "$( [ "$(state_of "$A/edited")" = "$before" ] && echo 0 || echo 1 )"
    gb status "$A"
    check "status: the report hides clean repositories and counts them" "got: $OUTPUT" \
        "$( ! contains "$OUTPUT" "  clean  " && contains "$OUTPUT" "1 clean" && contains "$OUTPUT" "Needs you: midmerge" && echo 0 || echo 1 )"
    gb status --long --only edited "$A"
    check "status: --long lists the files in words, spaces kept" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "new      extra file.txt" && contains "$OUTPUT" "changed  readme.txt" && echo 0 || echo 1 )"
    gb status --verbose --only clean "$A"
    check "status: --verbose shows a clean repository" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "clean" && [ "$RC" -eq 0 ] && echo 0 || echo 1 )"
fi

# --- pull: the plain cases -------------------------------------------------
if describe "pull: up to date, fast-forward, ahead"; then
    world
    repo same
    repo behind
    repo ahead
    commit "$B/behind" news.txt "news" "Add the news"
    commit "$B/behind" more.txt "more" "Add more"
    publish "$B/behind"
    commit "$A/ahead" mine.txt "mine" "Local work"
    gb pull --porcelain "$A"
    check "pull: states of the three plain cases" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(st same)" = "uptodate" ] && [ "$(st behind)" = "updated" ] && [ "$(st ahead)" = "ahead" ] && echo 0 || echo 1 )"
    check "pull: the branch is now where the server is" "heads differ" \
        "$( [ "$(head_of "$A/behind")" = "$(head_of "$B/behind")" ] && [ -f "$A/behind/more.txt" ] && echo 0 || echo 1 )"
    check "pull: the move is written in the journal" "journal: $(cat "$GH_BATCH_STATE_DIR/journal.tsv" 2>/dev/null)" \
        "$( contains "$(cat "$GH_BATCH_STATE_DIR/journal.tsv" 2>/dev/null)" "fast-forward" && echo 0 || echo 1 )"
    commit "$B/behind" third.txt "third" "Add a third file"
    publish "$B/behind"
    gb pull "$A"
    check "pull: the report names what arrived and sums up" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Add a third file" && contains "$OUTPUT" "1 updated" && contains "$OUTPUT" "1 up to date" && ! contains "$OUTPUT" "Needs you" && echo 0 || echo 1 )"
fi

if describe "pull: pending changes are kept, or protect the repository, and files in the way make way"; then
    world
    repo apart
    repo overlap
    repo untracked
    repo ignored
    commit "$B/apart" other.txt "other" "Touch another file"
    publish "$B/apart"
    printf 'my edit\n' >> "$A/apart/readme.txt"
    commit "$B/overlap" readme.txt "server version" "Rewrite the readme"
    publish "$B/overlap"
    printf 'my edit\n' >> "$A/overlap/readme.txt"
    commit "$B/untracked" data.txt "server data" "Add data"
    publish "$B/untracked"
    printf 'my data\n' > "$A/untracked/data.txt"
    commit "$B/ignored" secret.cfg "server" "Add a file ignored elsewhere"
    publish "$B/ignored"
    printf 'secret.cfg\n' > "$A/ignored/.git/info/exclude"
    printf 'my secret\n' > "$A/ignored/secret.cfg"
    s_overlap=$(state_of "$A/overlap")
    s_untracked=$(state_of "$A/untracked")
    s_ignored=$(state_of "$A/ignored")
    gb pull --porcelain "$A"
    check "pull: an edit in another file is kept through the update" "got: $(st apart), $(tail -n 1 "$A/apart/readme.txt")" \
        "$( [ "$(st apart)" = "updated" ] && [ "$(tail -n 1 "$A/apart/readme.txt")" = "my edit" ] && [ -f "$A/apart/other.txt" ] && echo 0 || echo 1 )"
    check "pull: an edit in the same file blocks, nothing changes" "got: $(st overlap) $(msg overlap)" \
        "$( [ "$(st overlap)" = "blocked" ] && [ "$(state_of "$A/overlap")" = "$s_overlap" ] && contains "$(msg overlap)" "readme.txt" && echo 0 || echo 1 )"
    check "pull: an untracked file in the way makes way, and is kept" "got: $(st untracked) $(msg untracked)" \
        "$( [ "$(st untracked)" = "updated" ] && [ "$(cat "$A/untracked/data.txt")" = "server data" ] && [ "$(kept_file "$A/untracked" data.txt)" = "my data" ] && contains "$(msg untracked)" "data.txt, which git did not track here, made way for the version of the server" && echo 0 || echo 1 )"
    check "pull: an ignored file in the way is never overwritten: it is kept" "got: $(st ignored), file: $(cat "$A/ignored/secret.cfg"), kept: $(kept_file "$A/ignored" secret.cfg)" \
        "$( [ "$(st ignored)" = "updated" ] && [ "$(cat "$A/ignored/secret.cfg")" = "server" ] && [ "$(kept_file "$A/ignored" secret.cfg)" = "my secret" ] && echo 0 || echo 1 )"
    check "pull: the report says what was kept aside, and how to compare" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "${TAB}$A/ignored${TAB}" && ! contains "$OUTPUT" "Kept aside" && echo 0 || echo 1 )"
    check "pull: a blocked repository makes the exit status 1" "got rc=$RC" "$( [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
    : "$s_untracked" "$s_ignored"
fi

if describe "pull: a file deleted here, and merge commits among the new ones"; then
    world
    repo back
    repo kept
    repo joined
    commit "$B/back" other.txt "other" "Add another file"
    publish "$B/back"
    git -C "$A/back" pull -q --ff-only
    commit "$B/back" readme.txt "server version" "Rewrite the readme"
    publish "$B/back"
    rm "$A/back/readme.txt"
    printf 'my edit\n' >> "$A/back/other.txt"
    commit "$B/kept" news.txt "news" "Add the news"
    publish "$B/kept"
    rm "$A/kept/readme.txt"
    commit "$B/joined" main.txt "main" "Main work"
    git -C "$B/joined" checkout -q -b side HEAD~1
    commit "$B/joined" side.txt "side" "Side work"
    git -C "$B/joined" checkout -q main
    git -C "$B/joined" merge -q --no-ff -m "Join the side work" side
    publish "$B/joined"
    gb pull --porcelain --except joined "$A"
    check "pull: a file deleted here and changed on the server comes back, and is named" "got: $(st back) $(msg back)" \
        "$( [ "$(st back)" = "updated" ] && contains "$(msg back)" "came back: readme.txt" && contains "$(msg back)" "other pending changes were kept" && [ "$(cat "$A/back/readme.txt")" = "server version" ] && [ "$(tail -n 1 "$A/back/other.txt")" = "my edit" ] && echo 0 || echo 1 )"
    check "pull: a file deleted here and left alone on the server stays deleted" "got: $(st kept) $(msg kept)" \
        "$( [ "$(st kept)" = "updated" ] && contains "$(msg kept)" "(your pending changes were kept)" && ! contains "$(msg kept)" "came back" && [ ! -e "$A/kept/readme.txt" ] && [ -f "$A/kept/news.txt" ] && echo 0 || echo 1 )"
    commit "$B/joined" last.txt "last" "Add the last file"
    publish "$B/joined"
    gb pull --only joined "$A"
    check "pull: the merge commits that arrive are counted" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "4 new commits" && contains "$OUTPUT" "Side work" && contains "$OUTPUT" "Add the last file" && contains "$OUTPUT" "... and 1 merge commit" && echo 0 || echo 1 )"
fi

# --- pull: both sides moved ------------------------------------------------
diverge() {
    # diverge NAME: a commit on the server and another one here, in
    # different files.
    repo "$1"
    commit "$B/$1" server.txt "server" "Server work"
    publish "$B/$1"
    commit "$A/$1" local.txt "local" "Local work"
}

clash() {
    # clash NAME: the same line changed on both sides.
    repo "$1"
    commit "$B/$1" readme.txt "server line" "Server rewrites the readme"
    publish "$B/$1"
    commit "$A/$1" readme.txt "local line" "Local rewrites the readme"
}

if describe "pull: diverged histories are reported by default"; then
    world
    diverge split
    before=$(state_of "$A/split")
    gb pull --porcelain "$A"
    check "pull: report is the default, nothing changes" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st split)" = "diverged" ] && [ "$RC" -eq 1 ] && [ "$(state_of "$A/split")" = "$before" ] && echo 0 || echo 1 )"
fi

if describe "pull: rebase replays the local commits"; then
    world
    diverge split
    local_subject="Local work"
    gb pull --porcelain --diverged rebase "$A"
    check "pull: a clean replay" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st split)" = "rebased" ] && [ "$RC" -eq 0 ] && echo 0 || echo 1 )"
    check "pull: the history is linear, the local commit on top" "log: $(git -C "$A/split" log --format=%s | tr '\n' '|')" \
        "$( [ "$(git -C "$A/split" log -1 --format=%s)" = "$local_subject" ] && [ "$(git -C "$A/split" rev-parse HEAD~1)" = "$(head_of "$B/split")" ] && [ "$(git -C "$A/split" rev-list --merges --count HEAD)" = 0 ] && echo 0 || echo 1 )"
    check "pull: the branch is attached and no operation is left" "state is odd" \
        "$( [ "$(git -C "$A/split" symbolic-ref --short HEAD)" = "main" ] && ! operation_in_progress "$A/split" && echo 0 || echo 1 )"
fi

if describe "pull: a conflict in a rebase is undone"; then
    world
    clash fight
    printf 'untracked stays\n' > "$A/fight/notes.txt"
    before=$(state_of "$A/fight")
    gb pull --porcelain --diverged rebase "$A"
    check "pull: the conflict is reported with its file" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st fight)" = "conflict" ] && [ "$RC" -eq 1 ] && contains "$(msg fight)" "readme.txt" && echo 0 || echo 1 )"
    check "pull: the repository is exactly as before" "the repository changed" \
        "$( [ "$(state_of "$A/fight")" = "$before" ] && ! operation_in_progress "$A/fight" && echo 0 || echo 1 )"
    git config --global gh-batch.diverged rebase
    gb pull --porcelain "$A"
    check "pull: the setting gh-batch.diverged is read" "got: $(st fight)" \
        "$( [ "$(st fight)" = "conflict" ] && echo 0 || echo 1 )"
fi

if describe "pull: the conditions of a safe rebase"; then
    world
    diverge dirty
    printf 'pending\n' >> "$A/dirty/readme.txt"
    diverge merged
    git -C "$A/merged" checkout -q -b side
    commit "$A/merged" side.txt "side" "Side work"
    git -C "$A/merged" checkout -q main
    git -C "$A/merged" merge -q --no-ff -m "Merge side" side
    diverge elsewhere
    git -C "$A/elsewhere" push -q origin HEAD:refs/heads/backup
    git -C "$A/elsewhere" fetch -q origin
    repo rewritten
    commit "$B/rewritten" a.txt "a" "Server commit that will vanish"
    publish "$B/rewritten"
    git -C "$A/rewritten" pull -q --ff-only
    commit "$A/rewritten" mine.txt "mine" "Local work"
    git -C "$B/rewritten" reset -q --hard HEAD~1
    commit "$B/rewritten" b.txt "b" "Server commit after the rewrite"
    git -C "$B/rewritten" push -q --force origin HEAD
    diverge inway
    commit "$B/inway" cache.dat "server cache" "Add a cache file"
    publish "$B/inway"
    printf 'cache.dat\n' > "$A/inway/.git/info/exclude"
    printf 'my cache\n' > "$A/inway/cache.dat"
    s_dirty=$(state_of "$A/dirty"); s_merged=$(state_of "$A/merged"); s_else=$(state_of "$A/elsewhere")
    s_rewritten=$(state_of "$A/rewritten"); s_inway=$(state_of "$A/inway")
    gb pull --porcelain --diverged rebase "$A"
    if git_at_least 2 40; then
        check "pull: uncommitted changes travel over the rebase" "got: $(st dirty) $(msg dirty)" \
            "$( [ "$(st dirty)" = "rebased" ] && contains "$(msg dirty)" "your uncommitted changes were kept" && [ "$(tail -n 1 "$A/dirty/readme.txt")" = "pending" ] && [ -f "$A/dirty/server.txt" ] && [ -z "$(git -C "$A/dirty" stash list)" ] && echo 0 || echo 1 )"
    else
        check "pull: no rebase over uncommitted changes (git older than 2.40)" "got: $(st dirty) $(msg dirty)" \
            "$( [ "$(st dirty)" = "diverged" ] && contains "$(msg dirty)" "uncommitted" && [ "$(state_of "$A/dirty")" = "$s_dirty" ] && echo 0 || echo 1 )"
    fi
    check "pull: no rebase of merge commits" "got: $(st merged) $(msg merged)" \
        "$( [ "$(st merged)" = "diverged" ] && contains "$(msg merged)" "merge commits" && [ "$(state_of "$A/merged")" = "$s_merged" ] && echo 0 || echo 1 )"
    check "pull: no rebase of commits already on a server" "got: $(st elsewhere) $(msg elsewhere)" \
        "$( [ "$(st elsewhere)" = "diverged" ] && contains "$(msg elsewhere)" "already on a server" && [ "$(state_of "$A/elsewhere")" = "$s_else" ] && echo 0 || echo 1 )"
    check "pull: no rebase on a rewritten history" "got: $(st rewritten) $(msg rewritten)" \
        "$( [ "$(st rewritten)" = "diverged" ] && contains "$(msg rewritten)" "rewritten" && [ "$(state_of "$A/rewritten")" = "$s_rewritten" ] && echo 0 || echo 1 )"
    check "pull: a rebase over an ignored file that the server added keeps it aside" "got: $(st inway) $(msg inway)" \
        "$( [ "$(st inway)" = "rebased" ] && contains "$(msg inway)" "cache.dat" && [ "$(cat "$A/inway/cache.dat")" = "server cache" ] && [ "$(kept_file "$A/inway" cache.dat)" = "my cache" ] && echo 0 || echo 1 )"
    : "$s_inway"
fi

if describe "pull: without merge-tree, uncommitted changes still stop a rebase"; then
    world
    diverge dirty
    printf 'pending\n' >> "$A/dirty/readme.txt"
    s_dirty=$(state_of "$A/dirty")
    GH_BATCH_HIDE=merge-tree gb pull --porcelain --diverged rebase "$A"
    check "pull: no rebase over uncommitted changes when git cannot tell beforehand" "got: $(st dirty) $(msg dirty)" \
        "$( [ "$(st dirty)" = "diverged" ] && contains "$(msg dirty)" "uncommitted" && [ "$(state_of "$A/dirty")" = "$s_dirty" ] && echo 0 || echo 1 )"
fi

if describe "pull: merge joins the histories or is undone"; then
    world
    diverge split
    clash fight
    before=$(state_of "$A/fight")
    gb pull --porcelain --diverged merge "$A"
    check "pull: a clean merge has two parents" "got: $(st split)" \
        "$( [ "$(st split)" = "merged" ] && [ "$(git -C "$A/split" rev-list --merges --count HEAD)" = 1 ] && [ -f "$A/split/server.txt" ] && [ -f "$A/split/local.txt" ] && echo 0 || echo 1 )"
    check "pull: a conflicting merge is undone" "got: $(st fight)" \
        "$( [ "$(st fight)" = "conflict" ] && [ "$(state_of "$A/fight")" = "$before" ] && ! operation_in_progress "$A/fight" && echo 0 || echo 1 )"
fi

# --- pull: what git does not track, in the way of the server ------------------
if describe "pull: an ignored file that the server starts to track makes way, and is kept"; then
    # The case that made this behaviour: the other machine stops ignoring a
    # file and commits its own version of it, while this machine holds
    # another one, ignored.
    world
    server cv
    clone_to "$A" cv
    clone_to "$B" cv
    printf 'CLAUDE.md\n' > "$B/cv/.gitignore"
    git -C "$B/cv" add .gitignore
    git -C "$B/cv" commit -q -m "Ignore the instructions"
    publish "$B/cv"
    git -C "$A/cv" pull -q --ff-only
    printf 'the long version of this machine\n' > "$A/cv/CLAUDE.md"
    printf 'the short version of the other machine\n' > "$B/cv/CLAUDE.md"
    printf '' > "$B/cv/.gitignore"
    git -C "$B/cv" add .gitignore CLAUDE.md
    git -C "$B/cv" commit -q -m "A Regular Commit to Synchronise"
    publish "$B/cv"
    repo same
    commit "$B/same" notes.md "the same notes" "Add the notes"
    publish "$B/same"
    printf 'the same notes\n' > "$A/same/notes.md"
    gb pull "$A"
    check "pull: the update goes through, without anything that needs you" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(head_of "$A/cv")" = "$(head_of "$B/cv")" ] && ! contains "$OUTPUT" "Needs you" && echo 0 || echo 1 )"
    check "pull: the version of the server is in place, the one of this machine kept" "file: $(cat "$A/cv/CLAUDE.md"), kept: $(kept_file "$A/cv" CLAUDE.md)" \
        "$( [ "$(cat "$A/cv/CLAUDE.md")" = "the short version of the other machine" ] && [ "$(kept_file "$A/cv" CLAUDE.md)" = "the long version of this machine" ] && echo 0 || echo 1 )"
    check "pull: the report names the file, the folder and how to compare" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "CLAUDE.md, which git did not track here, made way for the version of the server: this machine's copy is kept in .git/gh-batch/kept/" && contains "$OUTPUT" "to compare: git -C $A/cv diff --no-index -- .git/gh-batch/kept/" && contains "$OUTPUT" "to take it back: cp -Rp $A/cv/.git/gh-batch/kept/" && echo 0 || echo 1 )"
    check "pull: the summary says what was kept aside" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Kept aside: cv (CLAUDE.md)." && echo 0 || echo 1 )"
    check "pull: an identical copy is not kept, and not mentioned" "got: $(kept_count "$A/same") $OUTPUT" \
        "$( [ "$(cat "$A/same/notes.md")" = "the same notes" ] && [ ! -d "$A/same/.git/gh-batch" ] && ! contains "$OUTPUT" "same (" && echo 0 || echo 1 )"
fi

if describe "pull: folders, links and odd names in the way"; then
    world
    repo shapes
    commit "$B/shapes" "notes/a.txt" "server a" "A file where a file of this machine is"
    commit "$B/shapes" "link.txt" "server link" "A file where a link of this machine is"
    commit "$B/shapes" "folder" "server folder file" "A file where a folder of this machine is"
    commit "$B/shapes" "with space [1].txt" "server odd" "An odd name"
    publish "$B/shapes"
    printf 'my notes, a file\n' > "$A/shapes/notes"
    ln -s readme.txt "$A/shapes/link.txt"
    mkdir -p "$A/shapes/folder"
    printf 'inside\n' > "$A/shapes/folder/inside.txt"
    printf 'my odd\n' > "$A/shapes/with space [1].txt"
    gb pull --porcelain "$A"
    check "pull: a file where the server needs a folder, a link, a folder and an odd name make way" "got: $(st shapes) $(msg shapes)" \
        "$( [ "$(st shapes)" = "updated" ] && [ "$(cat "$A/shapes/notes/a.txt")" = "server a" ] && [ "$(cat "$A/shapes/link.txt")" = "server link" ] && [ ! -L "$A/shapes/link.txt" ] && [ "$(cat "$A/shapes/folder")" = "server folder file" ] && [ "$(cat "$A/shapes/with space [1].txt")" = "server odd" ] && echo 0 || echo 1 )"
    check "pull: each is kept as it was, the link as a link" "kept: $(kept_count "$A/shapes")" \
        "$( [ "$(kept_file "$A/shapes" notes)" = "my notes, a file" ] && [ -L "$(printf '%s' "$A"/shapes/.git/gh-batch/kept/*/link.txt)" ] && [ "$(kept_file "$A/shapes" folder/inside.txt)" = "inside" ] && [ "$(kept_file "$A/shapes" "with space [1].txt")" = "my odd" ] && echo 0 || echo 1 )"
    check "pull: the readme that the link pointed to is untouched" "readme: $(cat "$A/shapes/readme.txt")" \
        "$( [ "$(cat "$A/shapes/readme.txt")" = "first line" ] && echo 0 || echo 1 )"
fi

if describe "pull: a refused update puts back what it set aside"; then
    world
    repo back
    commit "$B/back" new.txt "server new" "Add a new file"
    commit "$B/back" readme.txt "server readme" "Rewrite the readme"
    publish "$B/back"
    printf 'my new\n' > "$A/back/new.txt"
    printf 'my edit\n' >> "$A/back/readme.txt"
    before=$(state_of "$A/back")
    gb pull --porcelain "$A"
    check "pull: the clash with the uncommitted change blocks, and the file in the way is back" "got: $(st back) $(msg back)" \
        "$( [ "$(st back)" = "blocked" ] && [ "$(cat "$A/back/new.txt")" = "my new" ] && [ "$(state_of "$A/back")" = "$before" ] && [ ! -d "$A/back/.git/gh-batch" ] && echo 0 || echo 1 )"
    check "pull: the message names the clash" "got: $(msg back)" \
        "$( contains "$(msg back)" "readme.txt" && contains "$(msg back)" "nothing was changed" && echo 0 || echo 1 )"
fi

if describe "pull: a merge never writes over an ignored file"; then
    world
    diverge joined
    commit "$B/joined" cache.dat "server cache" "Add a cache file"
    publish "$B/joined"
    printf 'cache.dat\n' > "$A/joined/.git/info/exclude"
    printf 'my cache\n' > "$A/joined/cache.dat"
    gb pull --porcelain --diverged merge "$A"
    check "pull: the merge goes through, the ignored file kept aside" "got: $(st joined) $(msg joined)" \
        "$( [ "$(st joined)" = "merged" ] && [ "$(cat "$A/joined/cache.dat")" = "server cache" ] && [ "$(kept_file "$A/joined" cache.dat)" = "my cache" ] && echo 0 || echo 1 )"
fi

if describe "fetch: says which files pull would set aside"; then
    world
    repo look
    commit "$B/look" data.txt "server data" "Add data"
    publish "$B/look"
    printf 'my data\n' > "$A/look/data.txt"
    remember look
    gb fetch --porcelain "$A"
    check "fetch: the file in the way is named, and nothing moves" "got: $(st look) $(msg look)" \
        "$( [ "$(st look)" = "behind" ] && contains "$(msg look)" "data.txt, which git does not track here, would make way for the version of the server and be kept" && untouched look && [ ! -d "$A/look/.git/gh-batch" ] && echo 0 || echo 1 )"
fi

if describe "pull: a marker left by a run cut short gives its notes"; then
    world
    repo calm
    mkdir -p "$GH_BATCH_STATE_DIR"
    printf '%s\nwhat it set aside is in %s\n' "$A/calm" "$A/calm/.git/gh-batch/kept/20200101-000000" > "$GH_BATCH_STATE_DIR/inflight.999999.0"
    gb pull "$A"
    check "pull: the warning names the repository and where its files are" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "cut short while it updated $A/calm" && contains "$OUTPUT" "what it set aside is in $A/calm/.git/gh-batch/kept/20200101-000000" && echo 0 || echo 1 )"
fi

# --- pull: the version of the server first -----------------------------------------
if describe "pull: --conflicts server replays, the server winning the lines both changed"; then
    world
    clash fight
    commit "$A/fight" local.txt "local" "Local work beside"
    old=$(head_of "$A/fight")
    gb pull --diverged rebase --conflicts server "$A"
    check "pull: the replay goes through, linear, with the clean local work" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "rebased" && [ "$(git -C "$A/fight" rev-list --merges --count HEAD)" = 0 ] && [ -f "$A/fight/local.txt" ] && ! operation_in_progress "$A/fight" && echo 0 || echo 1 )"
    check "pull: the line of the server won, this machine's version is kept" "readme: $(cat "$A/fight/readme.txt"), kept: $(kept_file "$A/fight" readme.txt)" \
        "$( [ "$(cat "$A/fight/readme.txt")" = "server line" ] && [ "$(kept_file "$A/fight" readme.txt)" = "local line" ] && echo 0 || echo 1 )"
    check "pull: the report says where the server won and where the commit is kept" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "the version of the server taken where both sides changed the same lines (readme.txt)" && contains "$OUTPUT" "refs/gh-batch/before-pull/main/" && contains "$OUTPUT" "left empty by the version of the server and dropped" && contains "$OUTPUT" "Kept aside: fight" && echo 0 || echo 1 )"
    check "pull: one backup, under before-pull, keeps the commit of before" "refs: $(backups "$A/fight")" \
        "$( [ "$(backups "$A/fight" | wc -l | tr -d ' ')" = 1 ] && contains "$(backups "$A/fight")" "$old refs/gh-batch/before-pull/main/" && echo 0 || echo 1 )"
    restore=$(restore_command)
    eval "$restore" >/dev/null 2>&1
    check "pull: the printed command restores the branch and its files" "restore: $restore" \
        "$( [ "$(head_of "$A/fight")" = "$old" ] && [ "$(cat "$A/fight/readme.txt")" = "local line" ] && echo 0 || echo 1 )"
fi

if describe "pull: --conflicts server with a merge, a binary file and two new files of one name"; then
    world
    clash joined
    repo pdf
    printf 'pdf\000base\n' > "$B/pdf/cv.pdf"
    git -C "$B/pdf" add cv.pdf
    git -C "$B/pdf" commit -q -m "Add the PDF"
    publish "$B/pdf"
    git -C "$A/pdf" pull -q --ff-only
    printf 'pdf\000server\n' > "$B/pdf/cv.pdf"
    git -C "$B/pdf" commit -q -am "Rebuild the PDF there"
    commit "$B/pdf" notes.md "server notes" "Notes there"
    publish "$B/pdf"
    printf 'pdf\000local\n' > "$A/pdf/cv.pdf"
    git -C "$A/pdf" commit -q -am "Rebuild the PDF here"
    commit "$A/pdf" notes.md "local notes" "Notes here"
    commit "$A/pdf" mine.txt "mine" "Work of this machine"
    gb pull --porcelain --diverged merge --conflicts server --only joined "$A"
    check "pull: a merge takes the line of the server" "got: $(st joined) $(msg joined)" \
        "$( [ "$(st joined)" = "merged" ] && [ "$(cat "$A/joined/readme.txt")" = "server line" ] && [ "$(git -C "$A/joined" rev-list --merges --count HEAD)" = 1 ] && echo 0 || echo 1 )"
    gb pull --porcelain --diverged rebase --conflicts server --only pdf "$A"
    check "pull: a PDF rebuilt on both sides and a file added on both take the server's version" "got: $(st pdf) $(msg pdf)" \
        "$( [ "$(st pdf)" = "rebased" ] && [ "$(tr -d '\000' < "$A/pdf/cv.pdf")" = "pdfserver" ] && [ "$(cat "$A/pdf/notes.md")" = "server notes" ] && [ "$(cat "$A/pdf/mine.txt")" = "mine" ] && echo 0 || echo 1 )"
    check "pull: this machine's PDF and notes are kept" "kept notes: $(kept_file "$A/pdf" notes.md)" \
        "$( [ "$(kept_file "$A/pdf" notes.md)" = "local notes" ] && [ "$(kept_file "$A/pdf" cv.pdf | tr -d '\000')" = "pdflocal" ] && echo 0 || echo 1 )"
fi

if describe "pull: what the version of the server cannot settle is undone"; then
    world
    repo gone
    git -C "$B/gone" rm -q readme.txt
    git -C "$B/gone" commit -q -m "Remove the readme"
    publish "$B/gone"
    commit "$A/gone" readme.txt "local edit" "Edit the readme"
    before=$(state_of "$A/gone")
    gb pull --porcelain --diverged rebase --conflicts server "$A"
    check "pull: a file deleted there and changed here stays a conflict, nothing changes" "got: $(st gone) $(msg gone)" \
        "$( [ "$(st gone)" = "conflict" ] && contains "$(msg gone)" "even with the version of the server first" && [ "$(state_of "$A/gone")" = "$before" ] && ! operation_in_progress "$A/gone" && echo 0 || echo 1 )"
    check "pull: no backup and no kept file are left behind" "refs: $(backups "$A/gone")" \
        "$( [ -z "$(backups "$A/gone")" ] && [ ! -d "$A/gone/.git/gh-batch" ] && echo 0 || echo 1 )"
fi

if describe "pull: the setting gh-batch.conflicts, the environment, and a bad value"; then
    world
    clash fight
    gb pull --conflicts nobody "$A"
    check "pull: a bad value is a bad invocation" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "report and server" && echo 0 || echo 1 )"
    gb fetch --porcelain --diverged rebase --conflicts server "$A"
    check "fetch: says that the server would win the lines both changed" "got: $(msg fight)" \
        "$( contains "$(msg fight)" "pull will try a rebase, the version of the server taken where both sides changed the same lines" && echo 0 || echo 1 )"
    git config --global gh-batch.diverged rebase
    git config --global gh-batch.conflicts server
    gb config
    check "config: the setting and its source" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "conflicts" && contains "$OUTPUT" "server" && echo 0 || echo 1 )"
    GH_BATCH_CONFLICTS=report gb pull --porcelain "$A"
    check "pull: the environment wins over the setting" "got: $(st fight)" \
        "$( [ "$(st fight)" = "conflict" ] && echo 0 || echo 1 )"
    gb pull --porcelain "$A"
    check "pull: the setting is read" "got: $(st fight) $(msg fight)" \
        "$( [ "$(st fight)" = "rebased" ] && [ "$(cat "$A/fight/readme.txt")" = "server line" ] && echo 0 || echo 1 )"
fi

if describe "push: the commits of the server are taken with their version first"; then
    world
    clash fight
    commit "$A/fight" more.txt "more" "More local work"
    clash empty
    gb push --yes --porcelain --diverged rebase --conflicts server "$A"
    check "push: pushed after a replay where the server won, and the server has it" "got: $(st fight) $(msg fight)" \
        "$( [ "$(st fight)" = "pushed" ] && contains "$(msg fight)" "the version of the server taken where both sides changed the same lines" && [ "$(git --git-dir="$SRV/fight.git" rev-parse main)" = "$(head_of "$A/fight")" ] && [ -f "$A/fight/more.txt" ] && echo 0 || echo 1 )"
    check "push: a commit left empty by the server leaves nothing to push, and says so" "got: $(st empty) $(msg empty)" \
        "$( [ "$(st empty)" = "rebased" ] && contains "$(msg empty)" "nothing is left to push" && [ "$(head_of "$A/empty")" = "$(git --git-dir="$SRV/empty.git" rev-parse main)" ] && echo 0 || echo 1 )"
fi

# --- pull: uncommitted changes carried over -------------------------------------------
lines20() {
    # lines20 DIR: a readme of twenty lines on the server and in both clones
    local i=1
    : > "$B/$1/readme.txt"
    while [ "$i" -le 20 ]; do
        printf 'line %s\n' "$i" >> "$B/$1/readme.txt"
        i=$((i + 1))
    done
    git -C "$B/$1" commit -q -am "Twenty lines"
    publish "$B/$1"
    git -C "$A/$1" pull -q --ff-only
}

if describe "pull: uncommitted changes travel over a fast-forward"; then
    world
    if git_at_least 2 40; then
        for r in far staged near clash user; do
            repo "$r"
            lines20 "$r"
        done
        for r in far staged near clash user; do
            sed 's/^line 2$/server line 2/' "$B/$r/readme.txt" > "$B/$r/x" && mv "$B/$r/x" "$B/$r/readme.txt"
            git -C "$B/$r" commit -q -am "The server changes line 2"
            publish "$B/$r"
        done
        sed 's/^line 18$/my line 18/' "$A/far/readme.txt" > "$A/far/x" && mv "$A/far/x" "$A/far/readme.txt"
        sed 's/^line 18$/my staged line 18/' "$A/staged/readme.txt" > "$A/staged/x" && mv "$A/staged/x" "$A/staged/readme.txt"
        git -C "$A/staged" add readme.txt
        sed 's/^line 4$/my staged line 4/' "$A/near/readme.txt" > "$A/near/x" && mv "$A/near/x" "$A/near/readme.txt"
        git -C "$A/near" add readme.txt
        sed 's/^line 2$/my line 2/' "$A/clash/readme.txt" > "$A/clash/x" && mv "$A/clash/x" "$A/clash/readme.txt"
        printf 'a stash of mine\n' > "$A/user/other.txt"
        git -C "$A/user" add other.txt
        git -C "$A/user" stash push -q -m "mine"
        sed 's/^line 18$/my line 18/' "$A/user/readme.txt" > "$A/user/x" && mv "$A/user/x" "$A/user/readme.txt"
        s_clash=$(state_of "$A/clash")
        gb pull --porcelain "$A"
        check "pull: an edit at another line of a file the server changed is carried over" "got: $(st far) $(msg far)" \
            "$( [ "$(st far)" = "updated" ] && contains "$(msg far)" "your uncommitted changes were kept, merged with the new version of readme.txt" && [ "$(sed -n 2p "$A/far/readme.txt")" = "server line 2" ] && [ "$(sed -n 18p "$A/far/readme.txt")" = "my line 18" ] && [ -z "$(git -C "$A/far" stash list)" ] && echo 0 || echo 1 )"
        check "pull: a staged change far from the server's stays staged" "status: $(git -C "$A/staged" status --porcelain)" \
            "$( [ "$(st staged)" = "updated" ] && [ "$(git -C "$A/staged" status --porcelain)" = "M  readme.txt" ] && echo 0 || echo 1 )"
        check "pull: a staged change close to the server's comes back unstaged" "got: $(msg near); status: $(git -C "$A/near" status --porcelain)" \
            "$( [ "$(st near)" = "updated" ] && contains "$(msg near)" "no longer staged" && [ "$(git -C "$A/near" status --porcelain)" = " M readme.txt" ] && [ "$(sed -n 4p "$A/near/readme.txt")" = "my staged line 4" ] && echo 0 || echo 1 )"
        check "pull: an edit of the same line blocks, nothing changes" "got: $(st clash) $(msg clash)" \
            "$( [ "$(st clash)" = "blocked" ] && contains "$(msg clash)" "touch the same lines, in readme.txt" && [ "$(state_of "$A/clash")" = "$s_clash" ] && echo 0 || echo 1 )"
        check "pull: a stash of the user is left as it was" "stashes: $(git -C "$A/user" stash list)" \
            "$( [ "$(st user)" = "updated" ] && [ "$(git -C "$A/user" stash list | wc -l | tr -d ' ')" = 1 ] && contains "$(git -C "$A/user" stash list)" "mine" && [ "$(sed -n 18p "$A/user/readme.txt")" = "my line 18" ] && echo 0 || echo 1 )"
        gb pull --porcelain --conflicts server --only clash "$A"
        check "pull: with the server first, the edit of the same line waits in the stash" "got: $(st clash) $(msg clash) rc=$RC" \
            "$( [ "$(st clash)" = "updated" ] && [ "$RC" -eq 1 ] && contains "$(msg clash)" "wait in the stash" && [ "$(sed -n 2p "$A/clash/readme.txt")" = "server line 2" ] && contains "$(git -C "$A/clash" stash list)" "gh-batch" && echo 0 || echo 1 )"
        git -C "$A/clash" stash pop -q >/dev/null 2>&1
        check "pull: the stash holds the edit" "readme: $(grep -c 'my line 2' "$A/clash/readme.txt")" \
            "$( grep -q 'my line 2' "$A/clash/readme.txt" && echo 0 || echo 1 )"
    else
        ok "pull: uncommitted changes travel over a fast-forward (skipped: git older than 2.40)"
    fi
fi

if describe "pull: changes that a stash would lose are never stashed"; then
    world
    if git_at_least 2 40; then
        for r in added untracked; do
            repo "$r"
            commit "$B/$r" readme.txt "server version" "The server rewrites the readme"
            publish "$B/$r"
        done
        printf 'new\n' > "$A/added/new.txt"
        git -C "$A/added" add -N new.txt
        printf 'my edit\n' >> "$A/added/readme.txt"
        git -C "$A/untracked" rm -q --cached readme.txt
        printf 'kept on the disk\n' >> "$A/untracked/readme.txt"
        s_added=$(state_of "$A/added"); s_untracked=$(state_of "$A/untracked")
        gb pull --porcelain "$A"
        check "pull: a file added with --intent-to-add keeps today's answer" "got: $(st added) $(msg added)" \
            "$( [ "$(st added)" = "blocked" ] && [ "$(state_of "$A/added")" = "$s_added" ] && echo 0 || echo 1 )"
        check "pull: a file that git stopped tracking keeps today's answer, and its content" "got: $(st untracked) $(msg untracked)" \
            "$( [ "$(st untracked)" = "blocked" ] && [ "$(state_of "$A/untracked")" = "$s_untracked" ] && [ "$(tail -n 1 "$A/untracked/readme.txt")" = "kept on the disk" ] && echo 0 || echo 1 )"
    else
        ok "pull: changes that a stash would lose are never stashed (skipped: git older than 2.40)"
    fi
fi

# --- pull: a rewritten history, and the other branches ----------------------------
if describe "pull: a rewritten history is followed when nothing here is new"; then
    world
    repo rewritten
    commit "$B/rewritten" a.txt "a" "Server commit that will vanish"
    publish "$B/rewritten"
    git -C "$A/rewritten" pull -q --ff-only
    git -C "$B/rewritten" reset -q --keep HEAD~1
    commit "$B/rewritten" b.txt "b" "Server commit after the rewrite"
    git -C "$B/rewritten" push -q --force-with-lease origin HEAD
    old=$(head_of "$A/rewritten")
    gb fetch --porcelain --diverged rebase "$A"
    check "fetch: says that pull will take the new history" "got: $(msg rewritten)" \
        "$( contains "$(msg rewritten)" "pull will take the new history, the old one kept under refs/gh-batch" && [ "$(head_of "$A/rewritten")" = "$old" ] && echo 0 || echo 1 )"
    gb pull --porcelain --diverged rebase "$A"
    check "pull: the branch takes the new history, the old commit kept" "got: $(st rewritten) $(msg rewritten)" \
        "$( [ "$(st rewritten)" = "reset" ] && contains "$(msg rewritten)" "the history of the server was rewritten; this clone held only its old commits (1)" && [ "$(head_of "$A/rewritten")" = "$(head_of "$B/rewritten")" ] && [ ! -e "$A/rewritten/a.txt" ] && contains "$(backups "$A/rewritten")" "$old refs/gh-batch/before-pull/main/" && echo 0 || echo 1 )"
    gb pull --porcelain "$A"
    check "pull: afterwards the clone is level with the server" "got: $(st rewritten)" \
        "$( [ "$(st rewritten)" = "uptodate" ] && echo 0 || echo 1 )"
fi

if describe "pull: the other branches that only lack commits of the server move forward"; then
    world
    repo branches
    git -C "$B/branches" checkout -q -b side
    commit "$B/branches" side.txt "side" "Side work"
    git -C "$B/branches" push -q -u origin side
    git -C "$A/branches" fetch -q
    git -C "$A/branches" branch -q --track side origin/side
    git -C "$A/branches" checkout -q -b busy origin/side
    git -C "$A/branches" checkout -q -b bookmark origin/main
    git -C "$A/branches" checkout -q main
    git -C "$A/branches" branch -q -u origin/side busy
    git -C "$A/branches" worktree add -q "$WORLD/busy" busy
    git -C "$B/branches" checkout -q main
    commit "$B/branches" news.txt "news" "News on main"
    git -C "$B/branches" push -q origin main
    git -C "$A/branches" pull -q --ff-only
    git -C "$A/branches" branch -q -f bookmark HEAD~1
    git -C "$A/branches" branch -q -u origin/main bookmark
    git -C "$B/branches" checkout -q side
    commit "$B/branches" more.txt "more" "More side work"
    git -C "$B/branches" push -q origin side
    side_before=$(git -C "$A/branches" rev-parse side)
    busy_before=$(git -C "$A/branches" rev-parse busy)
    bookmark_before=$(git -C "$A/branches" rev-parse bookmark)
    gb fetch --porcelain "$A"
    check "fetch: says which branch pull would move" "got: $(st branches) $(msg branches)" \
        "$( [ "$(st branches)" = "behind" ] && contains "$(msg branches)" "the branch side lacks 1 new commit of the server: pull will move it forward" && [ "$(git -C "$A/branches" rev-parse side)" = "$side_before" ] && echo 0 || echo 1 )"
    gb pull --porcelain "$A"
    check "pull: the branch moves forward, the one of a worktree stays" "got: $(st branches) $(msg branches)" \
        "$( [ "$(st branches)" = "updated" ] && contains "$(msg branches)" "the branch side also moved forward: 1 new commit" && [ "$(git -C "$A/branches" rev-parse side)" = "$(git -C "$B/branches" rev-parse side)" ] && [ "$(git -C "$A/branches" rev-parse busy)" = "$busy_before" ] && echo 0 || echo 1 )"
    check "pull: the move is in the journal" "journal: $(cat "$GH_BATCH_STATE_DIR/journal.tsv" 2>/dev/null)" \
        "$( contains "$(cat "$GH_BATCH_STATE_DIR/journal.tsv" 2>/dev/null)" "fast-forward:side" && echo 0 || echo 1 )"
    check "pull: a bookmark that follows main under another name stays where it is" "bookmark: $(git -C "$A/branches" rev-parse bookmark) before: $bookmark_before" \
        "$( [ "$(git -C "$A/branches" rev-parse bookmark)" = "$bookmark_before" ] && ! contains "$(msg branches)" "bookmark" && echo 0 || echo 1 )"
fi

# --- pull: states that are reported and left alone ---------------------------
if describe "pull: repositories that are left alone"; then
    world
    repo detached
    repo nobranch
    repo midmerge
    repo vanished
    repo locked
    git -C "$A/detached" checkout -q --detach
    git -C "$A/nobranch" checkout -q -b topic
    commit "$A/midmerge" readme.txt "mine" "Mine"
    git -C "$A/midmerge" checkout -q -b side HEAD~1
    commit "$A/midmerge" readme.txt "theirs" "Theirs"
    git -C "$A/midmerge" checkout -q main
    git -C "$A/midmerge" merge -q side >/dev/null 2>&1
    git -C "$B/vanished" checkout -q -b work
    commit "$B/vanished" w.txt "w" "Work"
    git -C "$B/vanished" push -q -u origin work
    git -C "$A/vanished" fetch -q
    git -C "$A/vanished" checkout -q work
    git -C "$B/vanished" push -q origin --delete work
    : > "$A/locked/.git/index.lock"
    git init -q "$A/lonely"
    commit "$A/lonely" f.txt "f" "Alone"
    remember detached nobranch midmerge vanished locked lonely
    gb pull --porcelain "$A"
    check "pull: the six states" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st detached)" = "detached" ] && [ "$(st nobranch)" = "noupstream" ] && [ "$(st midmerge)" = "unfinished" ] && [ "$(st vanished)" = "gone" ] && [ "$(st locked)" = "busy" ] && [ "$(st lonely)" = "localonly" ] && echo 0 || echo 1 )"
    rm -f "$A/locked/.git/index.lock"
    check "pull: none of them was touched" "a repository changed" \
        "$( untouched detached nobranch midmerge vanished locked lonely && echo 0 || echo 1 )"
fi

if describe "pull: a linked worktree and a shallow clone"; then
    world
    repo main
    git -C "$A/main" worktree add -q "$A/linked" -b second >/dev/null 2>&1
    server thin
    commit "$B" ignore me not 2>/dev/null || true
    clone_to "$B" thin
    commit "$B/thin" two.txt "2" "Second"
    commit "$B/thin" three.txt "3" "Third"
    publish "$B/thin"
    git clone -q --depth 1 "file://$SRV/thin.git" "$A/thin"
    commit "$B/thin" four.txt "4" "Fourth"
    publish "$B/thin"
    gb pull --porcelain "$A"
    check "pull: a linked worktree is skipped, a shallow clone moves forward" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st linked)" = "skipped" ] && [ "$(st thin)" = "updated" ] && [ -f "$A/thin/four.txt" ] && echo 0 || echo 1 )"
    commit "$B/thin" five.txt "5" "Fifth"
    publish "$B/thin"
    commit "$A/thin" mine.txt "mine" "Local work"
    gb pull --porcelain --diverged rebase "$A"
    check "pull: no rebase in a shallow clone" "got: $(st thin) $(msg thin)" \
        "$( [ "$(st thin)" = "diverged" ] && contains "$(msg thin)" "shallow" && echo 0 || echo 1 )"
fi

if describe "pull: hostile git settings change nothing"; then
    world
    repo behind
    repo overlap
    diverge split
    commit "$B/behind" n.txt "n" "News"
    publish "$B/behind"
    commit "$B/overlap" readme.txt "server" "Server"
    publish "$B/overlap"
    printf 'mine\n' >> "$A/overlap/readme.txt"
    git config --global pull.rebase true
    git config --global rebase.autoStash true
    git config --global merge.autoStash true
    git config --global merge.ff false
    git config --global branch.main.mergeOptions "--squash"
    git -C "$A/behind" config branch.main.mergeOptions "--squash --no-ff"
    before=$(state_of "$A/overlap")
    gb pull --porcelain "$A"
    check "pull: fast-forward, blocked and diverged as without the settings" "got: $OUTPUT" \
        "$( [ "$(st behind)" = "updated" ] && [ "$(head_of "$A/behind")" = "$(head_of "$B/behind")" ] && [ "$(st overlap)" = "blocked" ] && [ "$(state_of "$A/overlap")" = "$before" ] && [ "$(st split)" = "diverged" ] && echo 0 || echo 1 )"
    check "pull: no stash was made behind the user's back" "a stash exists" \
        "$( [ -z "$(git -C "$A/overlap" stash list)" ] && echo 0 || echo 1 )"
fi

if describe "pull: a repository that git refuses to read is reported"; then
    world
    repo owned
    OUTPUT=$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 "$GB" pull --porcelain "$A" 2>&1); RC=$?
    check "pull: dubious ownership is unreadable, not silently dropped" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st owned)" = "unreadable" ] && [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
fi

# --- fetch and --dry-run -----------------------------------------------------
if describe "fetch: look without touching"; then
    world
    repo behind
    diverge split
    commit "$B/behind" n.txt "n" "News from the server"
    publish "$B/behind"
    s_behind=$(state_of "$A/behind"); s_split=$(state_of "$A/split")
    gb fetch --porcelain "$A"
    check "fetch: behind and diverged are announced" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st behind)" = "behind" ] && [ "$(st split)" = "diverged" ] && echo 0 || echo 1 )"
    check "fetch: no branch and no file moved" "a repository changed" \
        "$( [ "$(state_of "$A/behind")" = "$s_behind" ] && [ "$(state_of "$A/split")" = "$s_split" ] && echo 0 || echo 1 )"
    gb pull --dry-run "$A"
    check "pull --dry-run: the same, with the commits that wait" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "News from the server" && [ "$(state_of "$A/behind")" = "$s_behind" ] && echo 0 || echo 1 )"
    gb status --porcelain "$A"
    check "status: behind is known after a fetch" "got: $(st behind)" \
        "$( [ "$(st behind)" = "behind" ] && echo 0 || echo 1 )"
fi

# --- failures of the network ---------------------------------------------------
if describe "pull: an unreachable server fails alone"; then
    world
    repo fine
    repo broken
    commit "$B/fine" n.txt "n" "News"
    publish "$B/fine"
    git -C "$A/broken" remote set-url origin "$SRV/nowhere.git"
    gb pull --porcelain "$A"
    check "pull: one failure, the others go on" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st broken)" = "failed" ] && [ "$(st fine)" = "updated" ] && [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
    git -C "$A/broken" remote set-url origin "https://user:hunter2secret@localhost:1/x.git"
    gb pull "$A"
    check "pull: a password in an address never reaches the report" "got: $OUTPUT" \
        "$( ! contains "$OUTPUT" "hunter2secret" && echo 0 || echo 1 )"
fi

if describe "engine: a server that never answers meets the deadline"; then
    world
    repo fine
    repo hang
    git -C "$A/hang" remote set-url origin "ssh://nowhere.invalid/hang.git"
    export GIT_SSH_COMMAND="$ROOT/tests/stub/hanging-ssh"
    started=$SECONDS
    gb pull --porcelain --timeout 2 "$A"
    took=$((SECONDS - started))
    unset GIT_SSH_COMMAND
    check "engine: the deadline ends the fetch and says so" "got rc=$RC after $took s: $OUTPUT" \
        "$( [ "$(st hang)" = "failed" ] && contains "$(msg hang)" "no answer" && [ "$(st fine)" = "uptodate" ] && [ "$took" -lt 15 ] && echo 0 || echo 1 )"
    sleep 0.3
    check "engine: no child of the fetch survives" "a stub ssh is still running" \
        "$( ! pgrep -f "$ROOT/tests/stub/hanging-ssh" >/dev/null 2>&1 && echo 0 || echo 1 )"
fi

if describe "engine: a signal stops the network steps at once"; then
    for sig in INT TERM; do
        world
        repo hang
        git -C "$A/hang" remote set-url origin "ssh://nowhere.invalid/hang.git"
        export GIT_SSH_COMMAND="$ROOT/tests/stub/hanging-ssh"
        start_bg pull --porcelain "$A"
        sleep 1.5
        if [ "$sig" = "INT" ]; then
            kill -INT -- "-$BG_PID" 2>/dev/null
        else
            kill -TERM "$BG_PID" 2>/dev/null
        fi
        ended=1
        wait_bg 10 && ended=0
        unset GIT_SSH_COMMAND
        check "engine: SIG$sig ends the run with status 130" "ended=$ended rc=$RC: $OUTPUT" \
            "$( [ "$ended" -eq 0 ] && [ "$RC" -eq 130 ] && [ "$(st hang)" = "interrupted" ] && echo 0 || echo 1 )"
        sleep 0.3
        check "engine: after SIG$sig no child survives and the scratch folder is gone" "leftovers found" \
            "$( ! pgrep -f "$ROOT/tests/stub/hanging-ssh" >/dev/null 2>&1 && ! contains " $(entries "${TMPDIR:-/tmp}")" " gh-batch." && echo 0 || echo 1 )"
    done
fi

if describe "engine: an interrupt lets a local step finish"; then
    world
    repo slow
    # A checkout filter that takes its time: the fast-forward is then a long
    # local step, in the middle of which the interrupt arrives.
    git config --global filter.slow.smudge 'sh -c "sleep 2; cat"'
    git config --global filter.slow.clean cat
    printf '*.slow filter=slow\n' > "$B/slow/.gitattributes"
    printf 'payload\n' > "$B/slow/big.slow"
    git -C "$B/slow" add .gitattributes big.slow
    git -C "$B/slow" commit -q -m "Add a file that is slow to check out"
    publish "$B/slow"
    start_bg pull --porcelain "$A"
    sleep 1.2
    kill -INT -- "-$BG_PID" 2>/dev/null
    ended=1
    wait_bg 20 && ended=0
    check "engine: the update is complete, not cut in the middle" "ended=$ended rc=$RC: $OUTPUT; status: $(git -C "$A/slow" status --porcelain)" \
        "$( [ "$ended" -eq 0 ] && [ "$(head_of "$A/slow")" = "$(head_of "$B/slow")" ] && [ "$(cat "$A/slow/big.slow" 2>/dev/null)" = "payload" ] && [ -z "$(git -C "$A/slow" status --porcelain)" ] && [ ! -f "$A/slow/.git/index.lock" ] && echo 0 || echo 1 )"
    check "engine: the run still reports the stop" "got rc=$RC" "$( [ "$RC" -eq 130 ] && echo 0 || echo 1 )"
fi

if describe "engine: the tool does not hold the pipe of its caller"; then
    world
    repo hooked
    commit "$B/hooked" n.txt "n" "News"
    publish "$B/hooked"
    printf '#!/bin/sh\nsleep 30 &\n' > "$A/hooked/.git/hooks/post-merge"
    chmod +x "$A/hooked/.git/hooks/post-merge"
    started=$SECONDS
    OUTPUT=$("$GB" pull --porcelain "$A" 2>&1); RC=$?
    took=$((SECONDS - started))
    check "engine: a command substitution returns although a hook left a process" "took $took s: $OUTPUT" \
        "$( [ "$took" -lt 10 ] && [ "$(st hooked)" = "updated" ] && echo 0 || echo 1 )"
fi

if describe "engine: one job or eight give the same report"; then
    world
    for r in r1 r2 r3 r4 r5 r6 r7 r8 r9; do repo "$r"; done
    for r in r2 r5 r8; do commit "$B/$r" n.txt "n" "News"; publish "$B/$r"; done
    for r in r3 r6; do commit "$A/$r" m.txt "m" "Mine"; done
    gb fetch --jobs 1 "$A"
    one=$OUTPUT
    gb fetch --jobs 8 "$A"
    check "engine: the order and the text do not depend on the number of jobs" "one job:
$one
eight jobs:
$OUTPUT" "$( [ "$one" = "$OUTPUT" ] && contains "$OUTPUT" "9 repositories" && echo 0 || echo 1 )"
fi

if describe "engine: one run at a time"; then
    world
    repo alpha
    mkdir -p "$GH_BATCH_STATE_DIR"
    sleep 60 &
    holder=$!
    printf '%s' "$holder" > "$GH_BATCH_STATE_DIR/lock"
    gb pull "$A"
    check "engine: a second run is refused while the first is alive" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 3 ] && contains "$OUTPUT" "another gh-batch" && echo 0 || echo 1 )"
    gb status "$A"
    check "engine: looking is always allowed" "got rc=$RC" "$( [ "$RC" -eq 0 ] && echo 0 || echo 1 )"
    kill "$holder" 2>/dev/null
    wait "$holder" 2>/dev/null
    gb pull "$A"
    check "engine: the lock of a dead run is taken over and released" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ ! -e "$GH_BATCH_STATE_DIR/lock" ] && echo 0 || echo 1 )"
fi

if describe "engine: without process groups the tool still works"; then
    world
    repo behind
    commit "$B/behind" n.txt "n" "News"
    publish "$B/behind"
    OUTPUT=$(GH_BATCH_ISOLATE=none "$GB" pull --porcelain "$A" 2>&1); RC=$?
    check "engine: the fallback updates as well" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st behind)" = "updated" ] && [ "$RC" -eq 0 ] && echo 0 || echo 1 )"
fi

# --- push: what is already committed -------------------------------------------
if describe "push: commits are pushed after one confirmation"; then
    world
    repo quiet
    repo ahead
    commit "$A/ahead" mine.txt "mine" "Local work"
    gb push --porcelain "$A"
    check "push: without a terminal the run asks for --yes and does nothing" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "--yes" && [ "$(git -C "$SRV/ahead.git" rev-parse main)" != "$(head_of "$A/ahead")" ] && echo 0 || echo 1 )"
    gb push --dry-run "$A"
    check "push --dry-run: the list, and nothing sent" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "push 1 commit" && contains "$OUTPUT" "dry run" && [ "$(git -C "$SRV/ahead.git" rev-parse main)" != "$(head_of "$A/ahead")" ] && echo 0 || echo 1 )"
    gb push --yes "$A"
    check "push: the commit reaches the server" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(git -C "$SRV/ahead.git" rev-parse main)" = "$(head_of "$A/ahead")" ] && contains "$OUTPUT" "pushed 1 commit" && contains "$OUTPUT" "1 pushed" && contains "$OUTPUT" "1 with nothing to push" && echo 0 || echo 1 )"
    check "push: the list comes before the report" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Plan:" && contains "$OUTPUT" "To do: a push from 1 repository." && contains "$OUTPUT" "Done:" && echo 0 || echo 1 )"
    gb push --porcelain "$A"
    check "push: nothing to push needs no confirmation" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(st ahead)" = "nothing" ] && echo 0 || echo 1 )"
    commit "$A/ahead" more.txt "more" "More local work"
    git config --global gh-batch.confirm false
    gb push --porcelain "$A"
    check "push: gh-batch.confirm false never asks" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(st ahead)" = "pushed" ] && echo 0 || echo 1 )"
fi

if describe "push: pending changes stay unless a commit is asked for"; then
    world
    repo edited
    printf 'changed\n' >> "$A/edited/readme.txt"
    printf 'new\n' > "$A/edited/new file.txt"
    before=$(state_of "$A/edited")
    gb push --porcelain --yes "$A"
    check "push: by default nothing is committed" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(st edited)" = "pending" ] && contains "$(msg edited)" "stay on this machine" && [ "$(state_of "$A/edited")" = "$before" ] && echo 0 || echo 1 )"
fi

# --- push: the automatic commit ---------------------------------------------------
if describe "push: --commit commits everything and pushes"; then
    world
    repo work
    printf 'changed\n' >> "$A/work/readme.txt"
    printf 'new\n' > "$A/work/new file.txt"
    mkdir -p "$A/work/sub"
    printf 'deep\n' > "$A/work/sub/deep.txt"
    commit "$A/work" gone.txt "gone" "Add a file to delete"
    rm "$A/work/gone.txt"
    printf 'ignored.log\n' > "$A/work/.gitignore"
    printf 'noise\n' > "$A/work/ignored.log"
    git config --global gh-batch.machine "test-machine"
    gb push --commit --dry-run "$A"
    check "push --commit --dry-run: the files are listed, nothing is committed" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "commit 5 files, then push 2 commits" && contains "$OUTPUT" "new      new file.txt" && contains "$OUTPUT" "deleted  gone.txt" && [ -n "$(git -C "$A/work" status --porcelain)" ] && echo 0 || echo 1 )"
    server_before=$(git -C "$SRV/work.git" rev-parse main)
    gb push --commit --yes "$A"
    check "push --commit: one commit, pushed, the tree is clean" "got rc=$RC: $OUTPUT; status: $(git -C "$A/work" status --porcelain)" \
        "$( [ "$RC" -eq 0 ] && [ -z "$(git -C "$A/work" status --porcelain)" ] && [ "$(git -C "$SRV/work.git" rev-parse main)" = "$(head_of "$A/work")" ] && contains "$OUTPUT" "committed 5 files, pushed 2 commits" && echo 0 || echo 1 )"
    subject=$(git -C "$A/work" log -1 --format=%s)
    body=$(git -C "$A/work" log -1 --format=%b)
    check "push --commit: the message has the date, the machine and the files" "subject: $subject; body: $body" \
        "$( [ "$subject" = "Work in progress, $(date '+%Y-%m-%d') (test-machine)" ] && contains "$body" "new      new file.txt" && contains "$body" "deleted  gone.txt" && contains "$body" "changed  readme.txt" && contains "$body" "sub/deep.txt" && echo 0 || echo 1 )"
    check "push --commit: an ignored file stays out" "it was committed" \
        "$( [ -z "$(git -C "$A/work" ls-files ignored.log)" ] && [ -f "$A/work/ignored.log" ] && echo 0 || echo 1 )"
    check "push --commit: the journal records the commit and the push" "journal: $(cat "$GH_BATCH_STATE_DIR/journal.tsv")" \
        "$( contains "$(cat "$GH_BATCH_STATE_DIR/journal.tsv")" "${TAB}commit${TAB}" && contains "$(cat "$GH_BATCH_STATE_DIR/journal.tsv")" "${TAB}push${TAB}$A/work${TAB}$server_before${TAB}$(head_of "$A/work")" && echo 0 || echo 1 )"
    printf 'again\n' >> "$A/work/readme.txt"
    gb push --commit --yes -m "End of day %d, %n file(s) from %h, 100%%" "$A"
    check "push -m: the text of the message is chosen" "subject: $(git -C "$A/work" log -1 --format=%s)" \
        "$( [ "$(git -C "$A/work" log -1 --format=%s)" = "End of day $(date '+%Y-%m-%d'), 1 file(s) from test-machine, 100%" ] && echo 0 || echo 1 )"
fi

if describe "push: the setting, and a repository that opts out"; then
    world
    repo joins
    repo optsout
    repo readonly
    printf 'a\n' >> "$A/joins/readme.txt"
    printf 'b\n' >> "$A/optsout/readme.txt"
    printf 'c\n' >> "$A/readonly/readme.txt"
    git config --global gh-batch.commit true
    git -C "$A/optsout" config gh-batch.commit false
    git -C "$A/readonly" config gh-batch.pullOnly true
    s_out=$(state_of "$A/optsout"); s_ro=$(state_of "$A/readonly")
    gb push --porcelain --yes "$A"
    check "push: gh-batch.commit true commits without the option" "got: $OUTPUT" \
        "$( [ "$(st joins)" = "pushed" ] && [ -z "$(git -C "$A/joins" status --porcelain)" ] && echo 0 || echo 1 )"
    check "push: a repository with gh-batch.commit false is left alone" "got: $(st optsout)" \
        "$( [ "$(st optsout)" = "pending" ] && [ "$(state_of "$A/optsout")" = "$s_out" ] && echo 0 || echo 1 )"
    check "push: gh-batch.pullOnly keeps a repository out" "got: $(st readonly)" \
        "$( [ "$(st readonly)" = "skipped" ] && [ "$(state_of "$A/readonly")" = "$s_ro" ] && echo 0 || echo 1 )"
    gb push --porcelain --yes --commit "$A"
    check "push: --commit does not override the opt-out of a repository" "got: $(st optsout)" \
        "$( [ "$(st optsout)" = "pending" ] && [ "$(state_of "$A/optsout")" = "$s_out" ] && echo 0 || echo 1 )"
    printf 'd\n' >> "$A/joins/readme.txt"
    s_joins=$(state_of "$A/joins")
    gb push --porcelain --yes --no-commit "$A"
    check "push: --no-commit wins over the setting" "got: $(st joins)" \
        "$( [ "$(st joins)" = "pending" ] && [ "$(state_of "$A/joins")" = "$s_joins" ] && echo 0 || echo 1 )"
fi

if describe "push: the guards of the automatic commit"; then
    world
    repo secret
    repo heavy
    repo flood
    repo nested
    repo both
    printf 'TOKEN=abc\n' > "$A/secret/.env"
    printf 'x\n' >> "$A/secret/readme.txt"
    head -c 2200000 /dev/zero > "$A/heavy/big.bin"
    for k in 1 2 3 4 5; do printf '%s\n' "$k" > "$A/flood/f$k.txt"; done
    git init -q "$A/nested/inner"
    commit "$A/nested/inner" i.txt "i" "Inner"
    commit "$A/both" done.txt "done" "Finished work"
    printf 'KEY\n' > "$A/both/server.pem"
    git config --global gh-batch.maxFileSize 1
    git config --global gh-batch.maxNewFiles 4
    remember secret heavy flood nested
    gb push --porcelain --yes --commit "$A"
    check "guard: a new file that looks like a secret" "got: $(st secret) $(msg secret)" \
        "$( [ "$(st secret)" = "notcommitted" ] && contains "$(msg secret)" ".env" && untouched secret && echo 0 || echo 1 )"
    check "guard: a file above the size limit" "got: $(st heavy) $(msg heavy)" \
        "$( [ "$(st heavy)" = "notcommitted" ] && contains "$(msg heavy)" "big.bin" && untouched heavy && echo 0 || echo 1 )"
    check "guard: too many new files at once" "got: $(st flood) $(msg flood)" \
        "$( [ "$(st flood)" = "notcommitted" ] && contains "$(msg flood)" "5 new files" && untouched flood && echo 0 || echo 1 )"
    check "guard: a git repository inside the repository" "got: $(st nested) $(msg nested)" \
        "$( [ "$(st nested)" = "notcommitted" ] && contains "$(msg nested)" "inner" && untouched nested && echo 0 || echo 1 )"
    check "guard: the commits that exist are pushed, the guarded files stay and are named" "got rc=$RC: $(st both) $(msg both)" \
        "$( [ "$(st both)" = "pushed" ] && contains "$(msg both)" "NOT committed" && contains "$(msg both)" "server.pem" && [ "$(git -C "$SRV/both.git" rev-parse main)" = "$(head_of "$A/both")" ] && [ -f "$A/both/server.pem" ] && [ -z "$(git -C "$A/both" ls-files server.pem)" ] && [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
    printf 'PUBLIC\n' > "$A/secret/id_ed25519.pub"
    printf '.env\n' > "$A/secret/.gitignore"
    gb push --porcelain --yes --commit --only secret "$A"
    check "guard: an ignored secret and a public key do not stop the commit" "got: $(st secret) $(msg secret)" \
        "$( [ "$(st secret)" = "pushed" ] && [ -z "$(git -C "$A/secret" ls-files .env)" ] && echo 0 || echo 1 )"
fi

if describe "push: a commit refused by a hook restores the staging area"; then
    world
    repo hooked
    printf 'one\n' > "$A/hooked/staged.txt"
    printf 'two\n' > "$A/hooked/unstaged.txt"
    git -C "$A/hooked" add staged.txt
    printf '#!/bin/sh\necho "the hook says no" >&2\nexit 1\n' > "$A/hooked/.git/hooks/pre-commit"
    chmod +x "$A/hooked/.git/hooks/pre-commit"
    before=$(state_of "$A/hooked")
    gb push --porcelain --yes --commit "$A"
    check "push: the refusal is reported with the words of the hook" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st hooked)" = "notcommitted" ] && contains "$(msg hooked)" "the hook says no" && [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
    check "push: what was staged is staged, what was not is not" "status: $(git -C "$A/hooked" status --porcelain | tr '\n' '|')" \
        "$( [ "$(state_of "$A/hooked")" = "$before" ] && echo 0 || echo 1 )"
fi

# --- push: when the server has moved ----------------------------------------------
if describe "push: the server has newer commits"; then
    world
    diverge split
    gb push --porcelain --yes "$A"
    check "push: with the default the refusal is reported, nothing changes here" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st split)" = "rejected" ] && [ "$RC" -eq 1 ] && contains "$(msg split)" "pull first" && [ "$(git -C "$A/split" log -1 --format=%s)" = "Local work" ] && [ ! -f "$A/split/server.txt" ] && echo 0 || echo 1 )"
    gb push --porcelain --yes --diverged rebase "$A"
    check "push: with rebase the commits of the server are taken, then all is pushed" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st split)" = "pushed" ] && [ "$RC" -eq 0 ] && [ "$(git -C "$SRV/split.git" rev-parse main)" = "$(head_of "$A/split")" ] && [ -f "$A/split/server.txt" ] && [ "$(git -C "$A/split" rev-list --merges --count HEAD)" = 0 ] && echo 0 || echo 1 )"
    clash fight
    before=$(state_of "$A/fight")
    gb push --porcelain --yes --diverged rebase --only fight "$A"
    check "push: a conflict on the way is undone and reported" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st fight)" = "conflict" ] && [ "$RC" -eq 1 ] && [ "$(state_of "$A/fight")" = "$before" ] && ! operation_in_progress "$A/fight" && echo 0 || echo 1 )"
    repo evening
    commit "$B/evening" theirs.txt "theirs" "Work of the other machine"
    publish "$B/evening"
    printf 'pending\n' > "$A/evening/pending.txt"
    gb push --porcelain --yes --commit --diverged rebase --only evening "$A"
    check "push --commit: commit, take the server's commits, push" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st evening)" = "pushed" ] && [ "$(git -C "$SRV/evening.git" rev-parse main)" = "$(head_of "$A/evening")" ] && [ -f "$A/evening/theirs.txt" ] && [ -z "$(git -C "$A/evening" status --porcelain)" ] && echo 0 || echo 1 )"
fi

if describe "push: a gap seen at the last fetch, under the default setting"; then
    world
    diverge split
    repo late
    commit "$B/late" theirs.txt "theirs" "Work of the other machine"
    publish "$B/late"
    printf 'pending\n' > "$A/late/pending.txt"
    git -C "$A/split" fetch -q
    git -C "$A/late" fetch -q
    server_split=$(git -C "$SRV/split.git" rev-parse main)
    remember split late
    gb push --porcelain --yes --commit "$A"
    check "push: under report a repository that has diverged is named, nothing is pushed" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st split)" = "diverged" ] && contains "$(msg split)" "left to you" && [ "$(git -C "$SRV/split.git" rev-parse main)" = "$server_split" ] && untouched split && [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
    check "push: under report nothing is committed where the server has new commits" "got: $(st late) $(msg late)" \
        "$( [ "$(st late)" = "behind" ] && contains "$(msg late)" "1 new commit on the server: pull it first" && contains "$(msg late)" "1 new: not committed" && untouched late && echo 0 || echo 1 )"
    gb sync --porcelain --yes --commit --only late "$A"
    check "push: sync takes the commits of the server, then commits and pushes" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -f "$A/late/theirs.txt" ] && [ -z "$(git -C "$A/late" status --porcelain)" ] && [ "$(git -C "$SRV/late.git" rev-parse main)" = "$(head_of "$A/late")" ] && echo 0 || echo 1 )"
fi

if describe "push: a hook of the server side or of this side that refuses"; then
    world
    repo guarded
    commit "$A/guarded" mine.txt "mine" "Local work"
    printf '#!/bin/sh\necho "pushing is closed today" >&2\nexit 1\n' > "$A/guarded/.git/hooks/pre-push"
    chmod +x "$A/guarded/.git/hooks/pre-push"
    gb push --porcelain --yes "$A"
    check "push: a refusing pre-push hook is a failure with its words" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st guarded)" = "failed" ] && [ "$RC" -eq 1 ] && contains "$(msg guarded)" "closed today" && echo 0 || echo 1 )"
    rm "$A/guarded/.git/hooks/pre-push"
    printf '#!/bin/sh\necho "the server says no" >&2\nexit 1\n' > "$SRV/guarded.git/hooks/pre-receive"
    chmod +x "$SRV/guarded.git/hooks/pre-receive"
    gb push --porcelain --yes --diverged rebase "$A"
    check "push: a refusal by the server is not mistaken for newer commits" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st guarded)" = "failed" ] && [ "$RC" -eq 1 ] && [ "$(git -C "$A/guarded" log -1 --format=%s)" = "Local work" ] && echo 0 || echo 1 )"
fi

# --- push: where a branch goes --------------------------------------------------------
if describe "push: branches and their destinations"; then
    world
    repo fresh
    repo renamed
    repo two
    git -C "$A/fresh" checkout -q -b topic
    commit "$A/fresh" t.txt "t" "Topic work"
    git -C "$A/renamed" checkout -q -b feature origin/main
    commit "$A/renamed" f.txt "f" "Feature work"
    commit "$A/two" a.txt "a" "Work on main"
    git -C "$A/two" checkout -q -b other
    git -C "$A/two" push -q -u origin other
    commit "$A/two" o.txt "o" "Work on other"
    git -C "$A/two" checkout -q main
    git config --global push.default matching
    main_before=$(git -C "$SRV/renamed.git" rev-parse main)
    gb push --porcelain --yes "$A"
    check "push: a branch that exists here only is reported, not published" "got: $(st fresh) $(msg fresh)" \
        "$( [ "$(st fresh)" = "noupstream" ] && ! git -C "$SRV/fresh.git" rev-parse -q --verify topic >/dev/null && echo 0 || echo 1 )"
    check "push: a branch that follows main under another name is not pushed onto main" "got: $(st renamed) $(msg renamed)" \
        "$( [ "$(git -C "$SRV/renamed.git" rev-parse main)" = "$main_before" ] && [ "$(st renamed)" = "noupstream" ] && ! git -C "$SRV/renamed.git" rev-parse -q --verify feature >/dev/null && echo 0 || echo 1 )"
    check "push: only the current branch goes, even with push.default matching" "other on the server moved" \
        "$( [ "$(st two)" = "pushed" ] && [ "$(git -C "$SRV/two.git" rev-parse main)" = "$(git -C "$A/two" rev-parse main)" ] && [ "$(git -C "$SRV/two.git" rev-parse other)" != "$(git -C "$A/two" rev-parse other)" ] && echo 0 || echo 1 )"
    git config --global --unset push.default
    commit "$A/two" b.txt "b" "More work on main"
    gb push --yes --only two "$A"
    check "push: the other branch with unpushed commits is named" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "the branch other has commits that are not pushed" && echo 0 || echo 1 )"
    gb push --porcelain --yes --set-upstream --only fresh "$A"
    check "push --set-upstream: the branch is published and followed" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st fresh)" = "pushed" ] && [ "$(git -C "$SRV/fresh.git" rev-parse topic)" = "$(head_of "$A/fresh")" ] && [ "$(git -C "$A/fresh" rev-parse --abbrev-ref 'topic@{u}')" = "origin/topic" ] && echo 0 || echo 1 )"
fi

if describe "push: repositories where nothing can be pushed"; then
    world
    repo detached
    git -C "$A/detached" checkout -q --detach
    printf 'x\n' >> "$A/detached/readme.txt"
    git init -q "$A/lonely"
    commit "$A/lonely" f.txt "f" "Alone"
    printf 'y\n' >> "$A/lonely/f.txt"
    s_det=$(state_of "$A/detached"); s_lon=$(state_of "$A/lonely")
    gb push --porcelain --yes --commit "$A"
    check "push: a detached HEAD and a repository without remote are reported, untouched" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st detached)" = "detached" ] && [ "$(st lonely)" = "localonly" ] && [ "$(state_of "$A/detached")" = "$s_det" ] && [ "$(state_of "$A/lonely")" = "$s_lon" ] && [ "$RC" -eq 0 ] && echo 0 || echo 1 )"
fi

# --- push: what GitHub says -----------------------------------------------------------
as_github() {
    # as_github NAME: the clone of machine A now names GitHub as its server;
    # a rewriting rule sends the traffic to the sandbox.
    git -C "$A/$1" remote set-url origin "https://github.com/owner/$1.git"
    git config --global "url.$SRV/.insteadOf" "https://github.com/owner/"
}

facts() {
    # facts NAME PRIVATE MAY_PUSH ARCHIVED: what the stub gh answers.
    mkdir -p "$GH_STUB_DIR/repos/owner"
    printf '%s\037%s\037%s\n' "$2" "$3" "$4" > "$GH_STUB_DIR/repos/owner/$1"
}

if describe "push: public repositories are marked, forbidden ones are not tried"; then
    world
    for r in open closed foreign frozen unknown; do
        repo "$r"
        as_github "$r"
        commit "$A/$r" mine.txt "mine" "Local work"
    done
    facts open false true false
    facts closed true true false
    facts foreign false false false
    facts frozen true true true
    gb push --yes "$A"
    plan=${OUTPUT%%Done:*}
    check "push: PUBLIC is written in the list, before the confirmation" "got: $OUTPUT" \
        "$( contains "$plan" "push 1 commit  [PUBLIC]" && contains "$plan" "1 of them PUBLIC" && echo 0 || echo 1 )"
    gb push --porcelain --yes "$A"
    commit "$A/open" more.txt "more" "More"
    commit "$A/closed" more.txt "more" "More"
    gb push --porcelain --yes "$A"
    check "push: the report marks the public one only" "got: $OUTPUT" \
        "$( contains "$(msg open)" "[PUBLIC]" && ! contains "$(msg closed)" "PUBLIC" && [ "$(st open)" = "pushed" ] && [ "$(st closed)" = "pushed" ] && echo 0 || echo 1 )"
    check "push: no push where GitHub gives no right, or to an archive" "got: $(st foreign) $(msg foreign) | $(st frozen) $(msg frozen)" \
        "$( [ "$(st foreign)" = "ahead" ] && contains "$(msg foreign)" "no right to push" && [ "$(st frozen)" = "ahead" ] && contains "$(msg frozen)" "archived" && echo 0 || echo 1 )"
    check "push: a repository unknown to GitHub is pushed without a mark" "got: $OUTPUT" \
        "$( [ "$(git -C "$SRV/unknown.git" rev-parse main)" = "$(head_of "$A/unknown")" ] && echo 0 || echo 1 )"
    commit "$A/open" third.txt "third" "Third"
    : > "$GH_STUB_DIR/calls"
    OUTPUT=$(GH_BATCH_HIDE=gh "$GB" push --porcelain --yes "$A" 2>&1); RC=$?
    check "push: without gh nothing is asked and nothing is marked" "got: $OUTPUT; calls: $(cat "$GH_STUB_DIR/calls")" \
        "$( [ "$(st open)" = "pushed" ] && ! contains "$(msg open)" "PUBLIC" && [ ! -s "$GH_STUB_DIR/calls" ] && echo 0 || echo 1 )"
fi

if describe "github: addresses are recognised in every form"; then
    world
    slug() { ( eval "$(sed -n '/^github_slug() {/,/^}/p' "$GB")"; github_slug "$1" ); }
    all=0
    for pair in \
        "https://github.com/Owner/Name.git=owner/name" \
        "https://github.com/owner/name=owner/name" \
        "https://github.com/owner/name/=owner/name" \
        "https://user:secret@github.com/owner/name.git=owner/name" \
        "git@github.com:owner/name.git=owner/name" \
        "ssh://git@github.com/owner/name.git=owner/name" \
        "ssh://git@github.com:22/owner/name=owner/name" \
        "git://github.com/owner/name.git=owner/name" \
        "https://gitlab.com/owner/name.git=" \
        "https://github.com/owner=" \
        "https://github.com/owner/name/extra=" \
        "/srv/git/name.git=" \
        "git@example.org:owner/name.git="; do
        url=${pair%%=*}; want=${pair##*=}
        got=$(slug "$url")
        [ "$got" = "$want" ] || { all=1; printf '     %s gave "%s", not "%s"\n' "$url" "$got" "$want"; }
    done
    check "github: thirteen addresses" "see above" "$all"
fi

# --- commit --------------------------------------------------------------------------
if describe "commit: a message, by Enter or by typing"; then
    world
    repo work
    repo quiet
    printf 'changed\n' >> "$A/work/readme.txt"
    printf 'new\n' > "$A/work/notes.txt"
    printf 'ignored.log\n' > "$A/work/.gitignore"
    printf 'noise\n' > "$A/work/ignored.log"
    server_before=$(git -C "$SRV/work.git" rev-parse main)
    gb commit --dry-run "$A"
    check "commit --dry-run: the files and the sentence, nothing committed" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "commit 3 files" && contains "$OUTPUT" "A Regular Commit to Synchronise" && contains "$OUTPUT" "Nothing was changed" && [ -n "$(git -C "$A/work" status --porcelain)" ] && echo 0 || echo 1 )"
    gb commit "$A"
    check "commit: without a terminal the run asks for --yes and does nothing" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "--yes" && [ -n "$(git -C "$A/work" status --porcelain)" ] && echo 0 || echo 1 )"
    gb commit --porcelain "$A"
    check "commit --porcelain: nothing can be asked" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "porcelain" && echo 0 || echo 1 )"
    gb commit --yes --porcelain "$A"
    check "commit --yes: one commit, the default sentence, not pushed" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(st work)" = "committed" ] && [ "$(st quiet)" = "clean" ] && [ -z "$(git -C "$A/work" status --porcelain)" ] && [ "$(git -C "$A/work" log -1 --format=%s)" = "A Regular Commit to Synchronise" ] && [ "$(git -C "$SRV/work.git" rev-parse main)" = "$server_before" ] && echo 0 || echo 1 )"
    body=$(git -C "$A/work" log -1 --format=%b)
    check "commit: the message lists the files and leaves an ignored one out" "body: $body" \
        "$( contains "$body" "readme.txt" && contains "$body" "notes.txt" && contains "$body" ".gitignore" && [ -z "$(git -C "$A/work" ls-files ignored.log)" ] && [ -f "$A/work/ignored.log" ] && echo 0 || echo 1 )"
    check "commit: the journal records the commit" "journal: $(cat "$GH_BATCH_STATE_DIR/journal.tsv")" \
        "$( contains "$(cat "$GH_BATCH_STATE_DIR/journal.tsv")" "${TAB}commit${TAB}" && echo 0 || echo 1 )"
    printf 'more\n' >> "$A/work/readme.txt"
    asked '\n' commit --only work "$A"
    check "commit: Enter takes the sentence" "got rc=$RC: $OUTPUT; subject: $(git -C "$A/work" log -1 --format=%s)" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Commit message" && [ "$(git -C "$A/work" log -1 --format=%s)" = "A Regular Commit to Synchronise" ] && [ -z "$(git -C "$A/work" status --porcelain)" ] && echo 0 || echo 1 )"
    printf 'more\n' >> "$A/work/readme.txt"
    asked 'Ship the notes\n' commit --only work "$A"
    check "commit: a typed line is the message" "subject: $(git -C "$A/work" log -1 --format=%s)" \
        "$( [ "$(git -C "$A/work" log -1 --format=%s)" = "Ship the notes" ] && echo 0 || echo 1 )"
    printf 'more\n' >> "$A/work/readme.txt"
    asked '   \n' commit --only work "$A"
    check "commit: a blank line is the same as Enter" "subject: $(git -C "$A/work" log -1 --format=%s)" \
        "$( [ "$(git -C "$A/work" log -1 --format=%s)" = "A Regular Commit to Synchronise" ] && echo 0 || echo 1 )"
    printf 'more\n' >> "$A/work/readme.txt"
    before=$(state_of "$A/work")
    asked '-\n' commit --only work "$A"
    check "commit: a minus sign does nothing" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Nothing was done." && [ "$(state_of "$A/work")" = "$before" ] && echo 0 || echo 1 )"
    asked '' commit --only work "$A"
    check "commit: the end of the input does nothing" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Nothing was done." && [ "$(state_of "$A/work")" = "$before" ] && echo 0 || echo 1 )"
    asked 'n\n' commit -m 'Nope %d' --only work "$A"
    check "commit -m: the confirmation can decline, and the text is shown" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Nope %d" && contains "$OUTPUT" "Nothing was done." && [ "$(state_of "$A/work")" = "$before" ] && echo 0 || echo 1 )"
    asked 'y\n' commit -m 'Notes of %d, %n file(s)' --only work "$A"
    check "commit -m: the text is chosen, and the date and the count are filled in" "subject: $(git -C "$A/work" log -1 --format=%s)" \
        "$( [ "$(git -C "$A/work" log -1 --format=%s)" = "Notes of $(date '+%Y-%m-%d'), 1 file(s)" ] && echo 0 || echo 1 )"
    git config --global gh-batch.message "Saved for later"
    printf 'again\n' >> "$A/work/readme.txt"
    gb commit --dry-run --only work "$A"
    check "commit: a configured message replaces the sentence" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Saved for later" && ! contains "$OUTPUT" "A Regular Commit to Synchronise" && echo 0 || echo 1 )"
    gb commit --yes --porcelain --only work "$A"
    check "commit: --yes uses the configured message" "subject: $(git -C "$A/work" log -1 --format=%s)" \
        "$( [ "$(st work)" = "committed" ] && [ "$(git -C "$A/work" log -1 --format=%s)" = "Saved for later" ] && echo 0 || echo 1 )"
fi

if describe "commit: what is left alone, and a repository without a remote"; then
    world
    repo secret
    repo opted
    repo readonly
    repo detached
    printf 'TOKEN=abc\n' > "$A/secret/.env"
    printf 'x\n' >> "$A/secret/readme.txt"
    printf 'b\n' >> "$A/opted/readme.txt"
    printf 'c\n' >> "$A/readonly/readme.txt"
    git -C "$A/detached" checkout -q --detach
    printf 'd\n' >> "$A/detached/readme.txt"
    git -C "$A/opted" config gh-batch.commit false
    git -C "$A/readonly" config gh-batch.pullOnly true
    git config --global gh-batch.commit false
    remember secret opted readonly detached
    gb commit --porcelain --yes "$A"
    check "commit: a new file that looks like a secret stops the commit" "got: $(st secret) $(msg secret)" \
        "$( [ "$(st secret)" = "notcommitted" ] && contains "$(msg secret)" ".env" && untouched secret && echo 0 || echo 1 )"
    check "commit: gh-batch.commit false inside a repository is respected" "got: $(st opted) $(msg opted)" \
        "$( [ "$(st opted)" = "pending" ] && contains "$(msg opted)" "false" && untouched opted && echo 0 || echo 1 )"
    check "commit: gh-batch.pullOnly keeps a repository out" "got: $(st readonly)" \
        "$( [ "$(st readonly)" = "skipped" ] && untouched readonly && echo 0 || echo 1 )"
    check "commit: a detached HEAD is left alone" "got: $(st detached) $(msg detached)" \
        "$( [ "$(st detached)" = "detached" ] && untouched detached && echo 0 || echo 1 )"
    git init -q "$A/lonely"
    printf 'f\n' > "$A/lonely/f.txt"
    gb commit --porcelain --yes --only lonely "$A"
    check "commit: a repository without a remote is committed, and stays here" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(st lonely)" = "committed" ] && contains "$(msg lonely)" "no remote" && [ -z "$(git -C "$A/lonely" status --porcelain)" ] && [ "$(git -C "$A/lonely" log -1 --format=%s)" = "A Regular Commit to Synchronise" ] && echo 0 || echo 1 )"
    check "commit: the general setting gh-batch.commit false does not block the command" "the lonely repository was not committed" \
        "$( [ "$(st lonely)" = "committed" ] && echo 0 || echo 1 )"
fi

if describe "commit: a refusing hook restores the staging area"; then
    world
    repo hooked
    printf 'one\n' > "$A/hooked/staged.txt"
    printf 'two\n' > "$A/hooked/unstaged.txt"
    git -C "$A/hooked" add staged.txt
    printf '#!/bin/sh\necho "the hook says no" >&2\nexit 1\n' > "$A/hooked/.git/hooks/pre-commit"
    chmod +x "$A/hooked/.git/hooks/pre-commit"
    before=$(state_of "$A/hooked")
    gb commit --porcelain --yes "$A"
    check "commit: the refusal is reported with the words of the hook" "got rc=$RC: $OUTPUT" \
        "$( [ "$(st hooked)" = "notcommitted" ] && contains "$(msg hooked)" "the hook says no" && [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
    check "commit: what was staged is staged, what was not is not" "status: $(git -C "$A/hooked" status --porcelain | tr '\n' '|')" \
        "$( [ "$(state_of "$A/hooked")" = "$before" ] && echo 0 || echo 1 )"
fi

if describe "commit push: commit, then push, and a declined push keeps the commit"; then
    world
    repo work
    repo ahead
    printf 'changed\n' >> "$A/work/readme.txt"
    commit "$A/ahead" mine.txt "mine" "Already committed"
    server_work=$(git -C "$SRV/work.git" rev-parse main)
    server_ahead=$(git -C "$SRV/ahead.git" rev-parse main)
    gb commit push --dry-run "$A"
    check "commit push --dry-run: the commit and the push are named, nothing moves" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "commit 1 file, then a push" && contains "$OUTPUT" "push 1 commit" && contains "$OUTPUT" "Nothing was changed" && [ -n "$(git -C "$A/work" status --porcelain)" ] && [ "$(git -C "$SRV/work.git" rev-parse main)" = "$server_work" ] && [ "$(git -C "$SRV/ahead.git" rev-parse main)" = "$server_ahead" ] && echo 0 || echo 1 )"
    asked '\nY\n' commit push --only work "$A"
    check "commit push: Enter commits, and the confirmation pushes" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Then, the push:" && [ "$(git -C "$A/work" log -1 --format=%s)" = "A Regular Commit to Synchronise" ] && [ "$(git -C "$SRV/work.git" rev-parse main)" = "$(head_of "$A/work")" ] && [ -z "$(git -C "$A/work" status --porcelain)" ] && echo 0 || echo 1 )"
    printf 'more\n' >> "$A/work/readme.txt"
    asked 'Ship the notes\nn\n' commit push --only work "$A"
    check "commit push: declining the push leaves the commit on this machine" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "The commits stay on this machine. Nothing was pushed." && [ "$(git -C "$A/work" log -1 --format=%s)" = "Ship the notes" ] && [ "$(git -C "$SRV/work.git" rev-parse main)" != "$(head_of "$A/work")" ] && echo 0 || echo 1 )"
    asked 'n\n' commit push --only ahead "$A"
    check "commit push: with nothing to commit, declining does nothing" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Nothing was done." && ! contains "$OUTPUT" "The commits stay" && [ "$(git -C "$SRV/ahead.git" rev-parse main)" = "$server_ahead" ] && echo 0 || echo 1 )"
    gb commit push --yes --porcelain "$A"
    check "commit push --yes: what was already committed is pushed, with no second commit" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "pushed${TAB}$A/work${TAB}" && contains "$OUTPUT" "pushed${TAB}$A/ahead${TAB}" && [ "$(git -C "$SRV/work.git" rev-parse main)" = "$(head_of "$A/work")" ] && [ "$(git -C "$SRV/ahead.git" rev-parse main)" = "$(head_of "$A/ahead")" ] && [ "$(git -C "$A/work" log -1 --format=%s)" = "Ship the notes" ] && echo 0 || echo 1 )"
fi

if describe "commit: the word push is not the name of a folder"; then
    world
    server push
    clone_to "$A" push
    printf 'changed\n' >> "$A/push/readme.txt"
    server_before=$(git -C "$SRV/push.git" rev-parse main)
    gb commit --yes --porcelain "$A/push"
    check "commit: a folder named push is committed and not pushed" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(st push)" = "committed" ] && [ "$(git -C "$SRV/push.git" rev-parse main)" = "$server_before" ] && echo 0 || echo 1 )"
    gb commit push --yes --porcelain "$A"
    check "commit push: the word push sends the commit" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "pushed${TAB}$A/push${TAB}" && [ "$(git -C "$SRV/push.git" rev-parse main)" = "$(head_of "$A/push")" ] && echo 0 || echo 1 )"
fi

# --- sync ---------------------------------------------------------------------------
if describe "sync: pull, then push"; then
    world
    repo behind
    repo ahead
    commit "$B/behind" n.txt "n" "News"
    publish "$B/behind"
    commit "$A/ahead" mine.txt "mine" "Local work"
    gb sync --yes "$A"
    check "sync: both steps, each with its summary" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "First, the pull:" && contains "$OUTPUT" "1 updated" && contains "$OUTPUT" "Then, the push:" && contains "$OUTPUT" "1 pushed" && [ "$(head_of "$A/behind")" = "$(head_of "$B/behind")" ] && [ "$(git -C "$SRV/ahead.git" rev-parse main)" = "$(head_of "$A/ahead")" ] && echo 0 || echo 1 )"
    commit "$B/behind" n2.txt "n2" "More news"
    publish "$B/behind"
    commit "$A/ahead" m2.txt "m2" "More local work"
    s_b=$(state_of "$A/behind"); srv_a=$(git -C "$SRV/ahead.git" rev-parse main)
    gb sync --dry-run "$A"
    check "sync --dry-run: nothing moves on either side" "got: $OUTPUT" \
        "$( [ "$(state_of "$A/behind")" = "$s_b" ] && [ "$(git -C "$SRV/ahead.git" rev-parse main)" = "$srv_a" ] && contains "$OUTPUT" "dry run" && echo 0 || echo 1 )"
fi

# --- several commands on one line ---------------------------------------------------
if describe "line: several commands, one after another"; then
    world
    repo alpha
    repo beta
    diverge apart
    server status
    clone_to "$A" status
    mkdir -p "$WORLD/here"
    here="$WORLD/here"
    git config --global gh-batch.root "$A"
    commit "$B/alpha" news.txt "news" "News from the other machine"
    publish "$B/alpha"
    printf 'mine\n' >> "$A/alpha/readme.txt"
    s_b=$(state_of "$A/beta")
    asked_in "$here" '\nY\n' pull commit push alpha
    check "line: pull, then commit with its question, then push with its own" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "gh-batch pull: 1 repository" && contains "$OUTPUT" "gh-batch commit: 1 repository" && contains "$OUTPUT" "Then, the push:" && [ "$(git -C "$A/alpha" log -2 --format=%s | tr '\n' '|')" = "A Regular Commit to Synchronise|News from the other machine|" ] && [ "$(git -C "$SRV/alpha.git" rev-parse main)" = "$(head_of "$A/alpha")" ] && [ "$(state_of "$A/beta")" = "$s_b" ] && echo 0 || echo 1 )"
    gb_in "$here" pull push --yes alpha
    check "line: a pull then a push is sync" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "gh-batch sync: 1 repository" && contains "$OUTPUT" "First, the pull:" && echo 0 || echo 1 )"
    printf 'more\n' >> "$A/alpha/readme.txt"
    s_a=$(state_of "$A/alpha")
    asked_in "$here" '-\n' commit status alpha
    check "line: a minus sign at the commit message ends the line there" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Nothing was done." && ! contains "$OUTPUT" "gh-batch status:" && [ "$(state_of "$A/alpha")" = "$s_a" ] && echo 0 || echo 1 )"
    gb_in "$here" fetch status apart alpha
    check "line: a repository that needs the user does not stop the next command" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && contains "$OUTPUT" "Needs you: apart (diverged)" && contains "$OUTPUT" "gh-batch status: 2 repositories" && echo 0 || echo 1 )"
    commit "$B/beta" news.txt "news" "News for beta"
    publish "$B/beta"
    s_b=$(state_of "$A/beta")
    gb_in "$here" pull status beta betta
    check "line: a misspelt name stops the line before its first command" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && ! contains "$OUTPUT" "gh-batch pull:" && [ "$(state_of "$A/beta")" = "$s_b" ] && echo 0 || echo 1 )"
    all=0
    for line in "pull pull beta" "sync push beta" "commit commit beta" "clone push -u beta" "pull status --manifest x beta" "clone log --since 2026-01-01"; do
        # shellcheck disable=SC2086  # each case is a list of words
        gb_in "$here" $line
        if [ "$RC" -ne 2 ]; then
            all=1
            printf '     %s gave rc=%s: %s\n' "$line" "$RC" "$OUTPUT"
        fi
    done
    check "line: a command given twice, and the options that mean two things, are refused" "see above" "$all"
    check "line: nothing moved while they were refused" "beta moved" \
        "$( [ "$(state_of "$A/beta")" = "$s_b" ] && echo 0 || echo 1 )"
    mkdir -p "$here/status"
    gb_in "$here" pull status beta
    check "line: a command that is also a folder here stops the run rather than guess" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "status is a command and also a folder here: write ./status" && [ "$(state_of "$A/beta")" = "$s_b" ] && echo 0 || echo 1 )"
    gb_in "$here" list ./status
    check "line: written as a path, that folder is a folder" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -z "$OUTPUT" ] && echo 0 || echo 1 )"
    rmdir "$here/status"
    gb_in "$here" status -- status
    check "line: after -- a word is a name, even the name of a command" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "gh-batch status: 1 repository" && echo 0 || echo 1 )"
    gb_in "$here" list status
    check "line: list keeps its words as folders or names" "got: $OUTPUT" \
        "$( [ "$OUTPUT" = "status" ] && echo 0 || echo 1 )"
    gb_in "$here" pull exec git gc
    check "line: exec after another command is refused, and the message says why" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "the command exec runs alone" && echo 0 || echo 1 )"
    gb_in "$here" commit push --dry-run alpha
    check "line: commit push stays one command, with one report" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "commit 1 file, then a push" && [ "$(printf '%s\n' "$OUTPUT" | grep -c '^gh-batch commit:')" -eq 1 ] && echo 0 || echo 1 )"
fi

if describe "line: an interrupt ends the line"; then
    world
    repo hang
    git -C "$A/hang" remote set-url origin "ssh://nowhere.invalid/hang.git"
    export GIT_SSH_COMMAND="$ROOT/tests/stub/hanging-ssh"
    start_bg fetch status "$A/hang"
    sleep 1.5
    kill -INT -- "-$BG_PID" 2>/dev/null
    ended=1
    wait_bg 10 && ended=0
    unset GIT_SSH_COMMAND
    check "line: SIGINT ends the line with status 130, and the next command never starts" "ended=$ended rc=$RC: $OUTPUT" \
        "$( [ "$ended" -eq 0 ] && [ "$RC" -eq 130 ] && contains "$OUTPUT" "gh-batch fetch:" && ! contains "$OUTPUT" "gh-batch status:" && echo 0 || echo 1 )"
    sleep 0.3
    check "line: after the interrupt no child survives and the scratch folders are gone" "leftovers found" \
        "$( ! pgrep -f "$ROOT/tests/stub/hanging-ssh" >/dev/null 2>&1 && ! contains " $(entries "${TMPDIR:-/tmp}")" " gh-batch." && echo 0 || echo 1 )"
fi

# --- reset ----------------------------------------------------------------------------
if describe "reset: level, behind, and commits here that the server lacks"; then
    world
    repo same
    repo behind
    repo ahead
    commit "$B/behind" news.txt "news" "Add the news"
    publish "$B/behind"
    commit "$A/ahead" mine.txt "mine" "Local work"
    old_behind=$(head_of "$A/behind")
    remember ahead
    gb reset --porcelain "$A"
    check "reset: level, moved forward, and commits that the server lacks kept" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && [ "$(st same)" = "level" ] && [ "$(st behind)" = "updated" ] && [ "$(st ahead)" = "ahead" ] && contains "$(msg ahead)" "1 commit here that the server lacks" && contains "$(msg ahead)" "--discard-local" && echo 0 || echo 1 )"
    check "reset: the branch behind is where the server is, its commit before kept" "refs: $(backups "$A/behind")" \
        "$( [ "$(head_of "$A/behind")" = "$(head_of "$B/behind")" ] && backup_of "$A/behind" "$old_behind" && echo 0 || echo 1 )"
    check "reset: without --discard-local the commits that the server lacks stay, untouched" "it changed" \
        "$( untouched ahead && [ -z "$(backups "$A/ahead")" ] && [ -z "$(backups "$A/same")" ] && echo 0 || echo 1 )"
    gb reset --verbose "$A"
    check "reset: the report names the commits kept and sums up" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Local work" && contains "$OUTPUT" "2 level with the server" && contains "$OUTPUT" "Needs you: ahead (ahead)" && echo 0 || echo 1 )"
fi

if describe "reset --discard-local: one confirmation, a backup, and the way back"; then
    world
    repo ahead
    commit "$A/ahead" mine.txt "mine" "Local work"
    old=$(head_of "$A/ahead")
    printf 'notes\n' > "$A/ahead/notes.txt"
    gb reset --discard-local "$A"
    check "reset --discard-local: without a terminal the run asks for --yes and does nothing" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "--yes" && [ "$(head_of "$A/ahead")" = "$old" ] && [ -z "$(backups "$A/ahead")" ] && echo 0 || echo 1 )"
    gb reset --discard-local --porcelain "$A"
    check "reset --discard-local --porcelain: nothing can be asked" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "porcelain" && [ "$(head_of "$A/ahead")" = "$old" ] && echo 0 || echo 1 )"
    asked 'n\n' reset --discard-local "$A"
    check "reset --discard-local: the plan is shown, and declining does nothing" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Plan:" && contains "$OUTPUT" "drop 1 commit that the server lacks" && contains "$OUTPUT" "Nothing was done." && [ "$(head_of "$A/ahead")" = "$old" ] && [ -z "$(backups "$A/ahead")" ] && echo 0 || echo 1 )"
    asked '\n' reset --discard-local "$A"
    check "reset --discard-local: Enter drops the commit, the branch is where the server is" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(head_of "$A/ahead")" = "$(git -C "$SRV/ahead.git" rev-parse main)" ] && [ ! -e "$A/ahead/mine.txt" ] && [ -z "$(git -C "$A/ahead" status --porcelain --untracked-files=no)" ] && contains "$OUTPUT" "1 reset" && echo 0 || echo 1 )"
    backup=$(git -C "$A/ahead" for-each-ref --format='%(refname)' refs/gh-batch)
    check "reset --discard-local: the old commit is kept under refs/gh-batch/before-reset/main" "refs: $(backups "$A/ahead")" \
        "$( backup_of "$A/ahead" "$old" && echo 0 || echo 1 )"
    check "reset --discard-local: an untracked file stays" "notes.txt is gone" \
        "$( [ "$(cat "$A/ahead/notes.txt" 2>/dev/null)" = "notes" ] && echo 0 || echo 1 )"
    restore=$(restore_command)
    check "reset --discard-local: the report prints the command that restores" "got: $OUTPUT" \
        "$( contains "$restore" "checkout --no-track --no-overwrite-ignore -B main $backup" && echo 0 || echo 1 )"
    eval "$restore" >/dev/null 2>&1
    check "reset --discard-local: that command brings back the commit and its files" "head: $(head_of "$A/ahead")" \
        "$( [ "$(head_of "$A/ahead")" = "$old" ] && [ "$(cat "$A/ahead/mine.txt" 2>/dev/null)" = "mine" ] && [ "$(cat "$A/ahead/notes.txt")" = "notes" ] && [ "$(git -C "$A/ahead" rev-parse --abbrev-ref 'main@{upstream}')" = "origin/main" ] && echo 0 || echo 1 )"
    check "reset --discard-local: the journal records the reset" "journal: $(cat "$GH_BATCH_STATE_DIR/journal.tsv" 2>/dev/null)" \
        "$( contains "$(cat "$GH_BATCH_STATE_DIR/journal.tsv" 2>/dev/null)" "${TAB}reset${TAB}reset${TAB}$A/ahead${TAB}$old${TAB}" && echo 0 || echo 1 )"
    gb reset --discard-local --yes --porcelain "$A"
    check "reset --discard-local: a second reset keeps a second backup" "refs: $(backups "$A/ahead")" \
        "$( [ "$(st ahead)" = "reset" ] && [ "$(backups "$A/ahead" | wc -l | tr -d ' ')" = 2 ] && echo 0 || echo 1 )"
    server spaced
    clone_to "$A" spaced "two words"
    commit "$A/two words" mine.txt "mine" "Local work"
    old_spaced=$(head_of "$A/two words")
    gb reset --discard-local --yes --only "two words" "$A"
    restore=$(restore_command)
    eval "$restore" >/dev/null 2>&1
    check "reset: the command that restores is quoted where a name holds a space" "got: $restore" \
        "$( contains "$restore" "'$A/two words'" && [ "$(head_of "$A/two words")" = "$old_spaced" ] && echo 0 || echo 1 )"
fi

if describe "reset --discard-local: a history rewritten on the server, with a new root"; then
    world
    repo paper
    commit "$B/paper" private/draft.txt "draft" "Add the private folder"
    commit "$B/paper" text.txt "text" "Write the text"
    publish "$B/paper"
    git -C "$A/paper" pull -q --ff-only
    old=$(head_of "$A/paper")
    printf 'scratch\n' > "$A/paper/scratch.txt"
    # The history is written again without the folder, from a new first
    # commit, and pushed by force, as git filter-repo leaves it.
    git init -q "$WORLD/new"
    commit "$WORLD/new" readme.txt "first line" "Start paper again"
    commit "$WORLD/new" text.txt "text" "Write the text"
    git -C "$WORLD/new" push -q --force "$SRV/paper.git" HEAD:refs/heads/main
    gb pull --porcelain "$A"
    check "rewritten history: pull reports it as diverged and changes nothing" "got: $(st paper) $(msg paper)" \
        "$( [ "$(st paper)" = "diverged" ] && [ "$(head_of "$A/paper")" = "$old" ] && echo 0 || echo 1 )"
    gb reset --porcelain "$A"
    check "rewritten history: reset names the rewrite, and waits for --discard-local" "got: $(st paper) $(msg paper)" \
        "$( [ "$RC" -eq 1 ] && [ "$(st paper)" = "diverged" ] && contains "$(msg paper)" "the history of the server was rewritten" && [ "$(head_of "$A/paper")" = "$old" ] && [ -z "$(backups "$A/paper")" ] && echo 0 || echo 1 )"
    gb reset --discard-local --yes --porcelain "$A"
    check "rewritten history: after reset --discard-local the clone equals the server" "got rc=$RC: $OUTPUT; status: $(git -C "$A/paper" status --porcelain | tr '\n' '|')" \
        "$( [ "$RC" -eq 0 ] && [ "$(st paper)" = "reset" ] && [ "$(head_of "$A/paper")" = "$(git -C "$SRV/paper.git" rev-parse main)" ] && [ -z "$(git -C "$A/paper" status --porcelain --untracked-files=no)" ] && [ "$(git -C "$A/paper" ls-files | tr '\n' ' ')" = "readme.txt text.txt " ] && [ ! -e "$A/paper/private" ] && echo 0 || echo 1 )"
    check "rewritten history: the backup reference holds the old head, the untracked file stays" "refs: $(backups "$A/paper")" \
        "$( [ "$(git -C "$A/paper" for-each-ref --format='%(objectname)' refs/gh-batch)" = "$old" ] && [ "$(git -C "$A/paper" show "$old:private/draft.txt")" = "draft" ] && [ "$(cat "$A/paper/scratch.txt")" = "scratch" ] && echo 0 || echo 1 )"
    gb pull --porcelain "$A"
    check "rewritten history: afterwards pull finds it up to date" "got: $(st paper)" \
        "$( [ "$(st paper)" = "uptodate" ] && echo 0 || echo 1 )"
fi

if describe "reset: what is left alone, and the files that git does not track"; then
    world
    for r in edited staged nobranch detached untracked inway; do
        repo "$r"
        commit "$B/$r" news.txt "news" "News for $r"
        publish "$B/$r"
    done
    printf 'mine\n' >> "$A/edited/readme.txt"
    printf 'staged\n' > "$A/staged/new.txt"
    git -C "$A/staged" add new.txt
    git -C "$A/nobranch" checkout -q -b topic
    git -C "$A/detached" checkout -q --detach
    printf 'keep\n' > "$A/untracked/keep.txt"
    printf 'my news\n' > "$A/inway/news.txt"
    remember edited staged nobranch detached
    gb reset --porcelain "$A"
    check "reset: uncommitted changes, staged or not, leave a repository alone" "got: $(st edited) $(msg edited); $(st staged)" \
        "$( [ "$(st edited)" = "pending" ] && [ "$(st staged)" = "pending" ] && contains "$(msg edited)" "1 new commit on the server, and uncommitted changes to tracked files: left to you" && untouched edited staged && echo 0 || echo 1 )"
    check "reset: a branch that follows nothing and a detached HEAD are left alone" "got: $(st nobranch), $(st detached)" \
        "$( [ "$(st nobranch)" = "noupstream" ] && [ "$(st detached)" = "detached" ] && untouched nobranch detached && echo 0 || echo 1 )"
    check "reset: untracked files are kept through the move" "got: $(st untracked) $(msg untracked)" \
        "$( [ "$(st untracked)" = "updated" ] && [ "$(cat "$A/untracked/keep.txt")" = "keep" ] && [ -f "$A/untracked/news.txt" ] && echo 0 || echo 1 )"
    check "reset: an untracked file in the way makes way, and is kept" "got: $(st inway) $(msg inway); refs: $(backups "$A/inway")" \
        "$( [ "$(st inway)" = "updated" ] && contains "$(msg inway)" "news.txt" && [ "$(cat "$A/inway/news.txt")" = "news" ] && [ "$(kept_file "$A/inway" news.txt)" = "my news" ] && [ -n "$(backups "$A/inway")" ] && echo 0 || echo 1 )"
    check "reset: no backup where nothing moved, and the exit status is 1" "got rc=$RC" \
        "$( [ "$RC" -eq 1 ] && [ -z "$(backups "$A/edited")$(backups "$A/staged")$(backups "$A/nobranch")$(backups "$A/detached")" ] && echo 0 || echo 1 )"
    repo ignored
    commit "$A/ignored" mine.txt "mine" "Local work"
    commit "$B/ignored" cache.dat "server cache" "Add a cache file"
    publish "$B/ignored"
    printf 'cache.dat\n' > "$A/ignored/.git/info/exclude"
    printf 'my cache\n' > "$A/ignored/cache.dat"
    gb reset --discard-local --yes --porcelain --only ignored "$A"
    check "reset --discard-local: an ignored file in the way is never overwritten: it is kept" "got: $(st ignored) $(msg ignored)" \
        "$( [ "$(st ignored)" = "reset" ] && contains "$(msg ignored)" "cache.dat" && [ "$(cat "$A/ignored/cache.dat")" = "server cache" ] && [ "$(kept_file "$A/ignored" cache.dat)" = "my cache" ] && [ -n "$(backups "$A/ignored")" ] && echo 0 || echo 1 )"
fi

if describe "reset --dry-run: look, change nothing"; then
    world
    repo behind
    repo ahead
    commit "$B/behind" news.txt "news" "News from the server"
    publish "$B/behind"
    commit "$A/ahead" mine.txt "mine" "Local work"
    remember behind ahead
    gb reset --dry-run --discard-local "$A"
    check "reset --dry-run: what would be done is said" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "take 1 new commit from the server" && contains "$OUTPUT" "News from the server" && contains "$OUTPUT" "drop 1 commit that the server lacks" && contains "$OUTPUT" "Nothing was changed (dry run)." && echo 0 || echo 1 )"
    check "reset --dry-run: no branch, no file and no reference moved" "a repository changed" \
        "$( untouched behind ahead && [ -z "$(backups "$A/behind")$(backups "$A/ahead")" ] && echo 0 || echo 1 )"
fi

# --- notification ---------------------------------------------------------------------
if describe "notify: the report is handed to a command"; then
    world
    repo behind
    clash fight
    commit "$B/behind" n.txt "n" "News"
    publish "$B/behind"
    git config --global gh-batch.notify "cat > '$WORLD/note.txt'; printf '%s %s' \"\$GH_BATCH_COMMAND\" \"\$GH_BATCH_STATUS\" > '$WORLD/note.env'"
    gb pull --only behind "$A"
    check "notify: silent by default" "a note was written" "$( [ ! -e "$WORLD/note.txt" ] && echo 0 || echo 1 )"
    gb pull --only behind --notify "$A"
    check "notify: --notify sends the report and says how the run went" "note: $(cat "$WORLD/note.txt" 2>/dev/null); env: $(cat "$WORLD/note.env" 2>/dev/null)" \
        "$( contains "$(cat "$WORLD/note.txt" 2>/dev/null)" "1 repository" && [ "$(cat "$WORLD/note.env" 2>/dev/null)" = "pull ok" ] && echo 0 || echo 1 )"
    rm -f "$WORLD/note.txt" "$WORLD/note.env"
    git config --global gh-batch.notifyOn attention
    gb pull --only behind "$A"
    check "notify: on attention only, a quiet run sends nothing" "a note was written" "$( [ ! -e "$WORLD/note.txt" ] && echo 0 || echo 1 )"
    gb pull --only fight "$A"
    check "notify: on attention only, a run that needs the user sends its report" "note: $(cat "$WORLD/note.txt" 2>/dev/null)" \
        "$( contains "$(cat "$WORLD/note.txt" 2>/dev/null)" "Needs you: fight" && [ "$(cat "$WORLD/note.env" 2>/dev/null)" = "pull attention" ] && echo 0 || echo 1 )"
fi

# --- clone: an account on GitHub ---------------------------------------------------
account() {
    # account LOGIN: the stub gh is logged in as LOGIN, and addresses of
    # GitHub lead to the servers of the sandbox.
    printf '%s\n' "$1" > "$GH_STUB_DIR/user"
    mkdir -p "$GH_STUB_DIR/list" "$GH_STUB_DIR/names"
    git config --global "url.$SRV/.insteadOf" "https://github.com/"
}

listed() {
    # listed OWNER NAME [FORK ARCHIVED PRIVATE SIZE_KB PUSHED]: one more
    # repository that GitHub lists for OWNER, served by the sandbox.
    local owner="$1" name="$2"
    if [ ! -d "$SRV/$owner/$name.git" ]; then
        mkdir -p "$SRV/$owner"
        server "$name"
        mv "$SRV/$name.git" "$SRV/$owner/$name.git"
    fi
    printf '%s/%s\037%s\037%s\037%s\037%s\037%s\037https://github.com/%s/%s\037git@github.com:%s/%s.git\n' \
        "$owner" "$name" "${3:-false}" "${4:-false}" "${5:-true}" "${6:-2048}" "${7:-2026-06-01T10:00:00Z}" \
        "$owner" "$name" "$owner" "$name" >> "$GH_STUB_DIR/list/$owner"
}

if describe "clone: the missing repositories of an account"; then
    world
    account me
    listed me alpha
    listed me beta false false false 4096
    listed me gamma
    git clone -q "https://github.com/me/alpha" "$A/alpha"
    mkdir -p "$A/deep/down"
    git clone -q "https://github.com/me/beta" "$A/deep/down/other-name"
    OUTPUT=$(cd "$WORLD" && "$GB" clone 2>&1); RC=$?
    check "clone: without a destination nothing is cloned" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "--into" && echo 0 || echo 1 )"
    gb clone --into "$A" --dry-run
    check "clone --dry-run: the list of what is missing, and nothing cloned" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "3 repositories of me on GitHub; 2 already under" && contains "$OUTPUT" "gamma" && ! contains "$OUTPUT" "  beta" && [ ! -e "$A/gamma" ] && echo 0 || echo 1 )"
    gb clone --into "$A"
    check "clone: without a terminal the run asks for --yes" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && [ ! -e "$A/gamma" ] && echo 0 || echo 1 )"
    gb clone --into "$A" --yes
    check "clone: the missing one is cloned, under the address of GitHub" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -f "$A/gamma/readme.txt" ] && [ "$(git -C "$A/gamma" config remote.origin.url)" = "https://github.com/me/gamma" ] && contains "$OUTPUT" "1 cloned" && echo 0 || echo 1 )"
    check "clone: a repository present under another name and depth is not cloned again" "beta was cloned twice" \
        "$( [ ! -e "$A/beta" ] && echo 0 || echo 1 )"
    check "clone: no temporary folder is left" "found: $(entries "$A")" \
        "$( ! contains "$(entries "$A")" ".gh-batch-clone" && echo 0 || echo 1 )"
    gb clone --into "$A" --yes
    check "clone: a second run finds nothing missing" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Nothing is missing" && echo 0 || echo 1 )"
    git config --global gh-batch.root "$B"
    OUTPUT=$(cd "$WORLD" && "$GB" clone --yes --porcelain 2>&1); RC=$?
    check "clone: gh-batch.root is the default destination" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -d "$B/alpha/.git" ] && [ -d "$B/beta/.git" ] && [ -d "$B/gamma/.git" ] && contains "$OUTPUT" "cloned${TAB}$B/alpha" && echo 0 || echo 1 )"
fi

if describe "clone: owners, layouts and filters"; then
    world
    account me
    listed me mine
    listed me forked true false
    listed me shelved false true
    listed me old false false true 100 "2020-03-01T00:00:00Z"
    listed lab tool
    listed lab data
    gb clone --into "$A" --yes me lab
    check "clone: the account goes flat, another owner in its own folder" "got rc=$RC: $(cd "$A" && find . -maxdepth 2 -name .git -prune -o -type d -print | sort | tr '\n' ' ')" \
        "$( [ -d "$A/mine/.git" ] && [ -d "$A/lab/tool/.git" ] && [ -d "$A/lab/data/.git" ] && [ ! -e "$A/tool" ] && echo 0 || echo 1 )"
    gb clone --into "$WORLD/flat" --yes --flat lab
    check "clone --flat: every owner at the top" "got: $(entries "$WORLD/flat")" \
        "$( [ -d "$WORLD/flat/tool/.git" ] && [ ! -e "$WORLD/flat/lab" ] && echo 0 || echo 1 )"
    gb clone --into "$WORLD/owners" --yes --by-owner --only mine
    check "clone --by-owner, --only: one repository, under its owner" "got: $(entries "$WORLD/owners")" \
        "$( [ -d "$WORLD/owners/me/mine/.git" ] && [ "$(entries "$WORLD/owners/me")" = "mine " ] && echo 0 || echo 1 )"
    gb clone --into "$WORLD/f1" --dry-run --no-forks --no-archived
    check "clone --no-forks --no-archived" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "mine" && contains "$OUTPUT" "old" && ! contains "$OUTPUT" "forked" && ! contains "$OUTPUT" "shelved" && echo 0 || echo 1 )"
    gb clone --into "$WORLD/f2" --dry-run --since 2025-01-01 --except 'fork*'
    check "clone --since, --except" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "mine" && ! contains "$OUTPUT" "  old" && ! contains "$OUTPUT" "forked" && contains "$OUTPUT" "shelved" && echo 0 || echo 1 )"
    gb clone --into "$WORLD/f3" --dry-run
    check "clone: the list shows the sizes and marks the public ones" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "private" && contains "$OUTPUT" "2 MB" && contains "$OUTPUT" "about" && echo 0 || echo 1 )"
    gb clone --into "$WORLD/f6" --dry-run --only old
    check "clone: the first line says how many the filters kept, a small total is under 1 MB" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "4 repositories of me on GitHub, 1 of them selected; 0 already under" && contains "$OUTPUT" "into $WORLD/f6 (under 1 MB)" && ! contains "$OUTPUT" "about under" && echo 0 || echo 1 )"
    gb clone --into "$WORLD/f4" --since yesterday
    check "clone: a date in another form is a usage error" "got rc=$RC" "$( [ "$RC" -eq 2 ] && echo 0 || echo 1 )"
    gb clone --into "$WORLD/f5" --dry-run nobody
    check "clone: an owner unknown to GitHub is an error, not an empty list" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 3 ] && contains "$OUTPUT" "nobody" && echo 0 || echo 1 )"
fi

if describe "clone: folders that are in the way"; then
    world
    account me
    listed me asfile
    listed me full
    listed me empty
    listed me other
    listed me moved
    listed me fine
    : > "$A/asfile"
    mkdir -p "$A/full" "$A/empty"
    printf 'mine\n' > "$A/full/notes.txt"
    git init -q "$A/other"
    commit "$A/other" x.txt "x" "Unrelated"
    git -C "$A/other" remote add origin "https://github.com/me/something-else"
    git clone -q "https://github.com/me/moved" "$A/moved"
    git -C "$A/moved" remote set-url origin "https://github.com/me/old-name"
    mkdir -p "$GH_STUB_DIR/names/me"
    printf 'me/moved\n' > "$GH_STUB_DIR/names/me/old-name"
    s_other=$(state_of "$A/other")
    gb clone --into "$A" --yes
    check "clone: a file, a filled folder and another repository are left alone" "got rc=$RC: $OUTPUT" \
        "$( [ -f "$A/asfile" ] && [ ! -e "$A/full/.git" ] && [ "$(cat "$A/full/notes.txt")" = "mine" ] && [ "$(state_of "$A/other")" = "$s_other" ] && [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
    check "clone: each of them is named with its reason" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "asfile is not cloned" && contains "$OUTPUT" "full is not cloned" && contains "$OUTPUT" "other is not cloned" && echo 0 || echo 1 )"
    check "clone: an empty folder is used, the rest is cloned" "got: $OUTPUT" \
        "$( [ -d "$A/empty/.git" ] && [ -d "$A/fine/.git" ] && echo 0 || echo 1 )"
    check "clone: a renamed repository is recognised and its new address given" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "moved is here under an older address" && contains "$OUTPUT" "remote set-url origin https://github.com/me/moved" && echo 0 || echo 1 )"
    gb clone --into "$A/fine" --dry-run
    check "clone: no clone inside a repository" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "inside a git repository" && echo 0 || echo 1 )"
fi

if describe "clone: failures leave nothing half-made"; then
    world
    account me
    listed me good
    listed me broken
    rm -rf "$SRV/me/broken.git"
    mkdir -p "$A/.gh-batch-clone.stale.999999" "$A/.gh-batch-clone.alive.$$"
    gb clone --into "$A" --yes --porcelain
    check "clone: one failure, the other is cloned" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && [ "$(st good)" = "cloned" ] && [ "$(st broken)" = "failed" ] && [ ! -e "$A/broken" ] && echo 0 || echo 1 )"
    check "clone: the leftover of a dead run is removed, the one of a live run is kept" "found: $(entries "$A")" \
        "$( [ ! -e "$A/.gh-batch-clone.stale.999999" ] && [ -d "$A/.gh-batch-clone.alive.$$" ] && ! contains "$(entries "$A")" "clone.broken" && echo 0 || echo 1 )"
    world
    account me
    listed me slow
    printf 'ssh\n' > "$GH_STUB_DIR/protocol"
    export GIT_SSH_COMMAND="$ROOT/tests/stub/hanging-ssh"
    start_bg clone --into "$A" --yes --porcelain
    sleep 1.5
    kill -INT -- "-$BG_PID" 2>/dev/null
    ended=1
    wait_bg 10 && ended=0
    unset GIT_SSH_COMMAND
    check "clone: an interrupt ends the clone and leaves no folder" "ended=$ended rc=$RC: $OUTPUT; found: $(entries "$A")" \
        "$( [ "$ended" -eq 0 ] && [ "$RC" -eq 130 ] && [ -z "$(entries "$A")" ] && echo 0 || echo 1 )"
fi

if describe "clone: --update pulls what was there"; then
    world
    account me
    listed me here
    listed me away
    git clone -q "https://github.com/me/here" "$A/here"
    git clone -q "https://github.com/me/here" "$B/here"
    commit "$B/here" n.txt "n" "News"
    publish "$B/here"
    gb clone --into "$A" --yes --update
    check "clone --update: the missing one is cloned, the present one is brought forward" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -d "$A/away/.git" ] && [ -f "$A/here/n.txt" ] && contains "$OUTPUT" "1 cloned" && contains "$OUTPUT" "1 updated" && echo 0 || echo 1 )"
fi

if describe "clone: without gh"; then
    world
    OUTPUT=$(GH_BATCH_HIDE=gh "$GB" clone --into "$A" --yes 2>&1); RC=$?
    check "clone: reading an account needs gh, and says so" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 3 ] && contains "$OUTPUT" "gh" && echo 0 || echo 1 )"
    rm -f "$GH_STUB_DIR/user"
    gb clone --into "$A" --yes
    check "clone: a gh that is not logged in is reported" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 3 ] && contains "$OUTPUT" "logged in" && echo 0 || echo 1 )"
fi

# --- clone: the organisations of the account ------------------------------------------
organisation() {
    # organisation LOGIN [TITLE]: the account of the stub gh belongs to one
    # more organisation, which shows the name TITLE on GitHub.
    printf '%s\n' "$1" >> "$GH_STUB_DIR/orgs"
    if [ -n "${2:-}" ]; then
        mkdir -p "$GH_STUB_DIR/titles"
        printf '%s\n' "$2" > "$GH_STUB_DIR/titles/$1"
    fi
}

settings() {
    # settings -> what the tool finds of its own in the settings of git
    git config --global --get-regexp '^gh-batch\.' 2>/dev/null
    return 0
}

if describe "clone: the organisations of the account"; then
    world
    account me
    listed me mine
    organisation Lab
    organisation guild
    listed Lab tool
    listed Lab data
    listed guild craft false false false
    gb clone --into "$A" --dry-run
    check "clone: the organisations of the account are read with it" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "4 repositories of me, Lab and guild on GitHub; 0 already under" && contains "$OUTPUT" "Lab/tool" && contains "$OUTPUT" "guild/craft" && contains "$OUTPUT" "PUBLIC" && [ -z "$(entries "$A")" ] && echo 0 || echo 1 )"
    mkdir -p "$A/Lab/.gh-batch-clone.stale.999999"
    gb clone --into "$A" --yes
    check "clone: the account at the top, each organisation in the folder of its name" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -d "$A/mine/.git" ] && [ -d "$A/Lab/tool/.git" ] && [ -d "$A/Lab/data/.git" ] && [ -d "$A/guild/craft/.git" ] && [ ! -e "$A/tool" ] && contains "$OUTPUT" "4 cloned" && echo 0 || echo 1 )"
    check "clone: the leftover of a dead run is removed from the folder of an organisation" "found: $(entries "$A/Lab")" \
        "$( [ "$(entries "$A/Lab")" = "data tool " ] && echo 0 || echo 1 )"
    check "clone: a run that asks nothing writes no setting" "settings: $(settings)" \
        "$( [ -z "$(settings)" ] && echo 0 || echo 1 )"
    gb clone --into "$A" --yes
    check "clone: a second run finds nothing missing in the organisations either" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "4 already under" && contains "$OUTPUT" "Nothing is missing" && echo 0 || echo 1 )"
    : > "$GH_STUB_DIR/calls"
    gb clone --into "$WORLD/alone" --yes --no-orgs
    check "clone --no-orgs: the account only, and GitHub is not asked for its organisations" "got: $(entries "$WORLD/alone"); calls: $(cat "$GH_STUB_DIR/calls")" \
        "$( [ "$(entries "$WORLD/alone")" = "mine " ] && ! contains "$(cat "$GH_STUB_DIR/calls")" "user/orgs" && echo 0 || echo 1 )"
    git config --global gh-batch.orgs false
    gb clone --into "$WORLD/never" --dry-run
    never=$OUTPUT
    gb clone --into "$WORLD/never" --dry-run --orgs
    check "clone: gh-batch.orgs false makes it the rule, --orgs the exception" "got: $never; then: $OUTPUT" \
        "$( contains "$never" "1 repository of me on GitHub" && contains "$OUTPUT" "4 repositories of me, Lab and guild on GitHub" && echo 0 || echo 1 )"
    git config --global --unset gh-batch.orgs
    : > "$GH_STUB_DIR/calls"
    gb clone --into "$WORLD/named" --yes me
    check "clone: an owner that is named is read alone" "got: $(entries "$WORLD/named"); calls: $(cat "$GH_STUB_DIR/calls")" \
        "$( [ "$(entries "$WORLD/named")" = "mine " ] && ! contains "$(cat "$GH_STUB_DIR/calls")" "user/orgs" && echo 0 || echo 1 )"
    gb clone --into "$WORLD/by-owner" --yes --by-owner
    check "clone --by-owner: the account in the folder of its name, like the organisations" "got: $(entries "$WORLD/by-owner")" \
        "$( [ -d "$WORLD/by-owner/me/mine/.git" ] && [ -d "$WORLD/by-owner/Lab/tool/.git" ] && [ "$(entries "$WORLD/by-owner")" = "Lab guild me " ] && echo 0 || echo 1 )"
    gb clone --into "$WORLD/flat" --yes --flat
    check "clone --flat: the organisations at the top too" "got: $(entries "$WORLD/flat")" \
        "$( [ "$(entries "$WORLD/flat")" = "craft data mine tool " ] && echo 0 || echo 1 )"
fi

if describe "clone: the folder of an organisation"; then
    world
    account me
    listed me mine
    organisation Lab
    organisation guild
    listed Lab tool
    listed Lab data
    listed guild craft
    git config --global gh-batch.lab.folder work/lab
    gb clone --into "$A" --yes
    check "clone: gh-batch.OWNER.folder names the folder, whatever the case of the owner" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -d "$A/work/lab/tool/.git" ] && [ -d "$A/work/lab/data/.git" ] && [ ! -e "$A/Lab" ] && [ -d "$A/guild/craft/.git" ] && contains "$OUTPUT" "into $A/work/lab/tool" && echo 0 || echo 1 )"
    gb config
    check "config: the folder of an owner is listed" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "lab in work/lab" && contains "$OUTPUT" "orgs " && echo 0 || echo 1 )"
    listed Lab extra
    git config --global gh-batch.lab.folder .
    gb clone --into "$A" --dry-run
    check "clone: a dot is the destination itself" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "  extra  " && ! contains "$OUTPUT" "/extra" && echo 0 || echo 1 )"
    git config --global gh-batch.lab.folder ../outside
    gb clone --into "$A" --dry-run
    check "clone: a folder that leaves the destination is refused, and the organisation named" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && contains "$OUTPUT" "the organisation Lab is left out" && contains "$OUTPUT" "it leaves $A" && ! contains "$OUTPUT" "extra" && echo 0 || echo 1 )"
    gb clone --into "$A" --dry-run Lab
    check "clone: for an owner that is named, such a folder is a usage error" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && contains "$OUTPUT" "gh-batch.Lab.folder" && echo 0 || echo 1 )"
    git config --global gh-batch.lab.folder mine
    gb clone --into "$A" --dry-run
    check "clone: a folder that is a repository is refused" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && contains "$OUTPUT" "$A/mine is a git repository itself" && echo 0 || echo 1 )"
    git config --global gh-batch.lab.folder a/b/c
    gb clone --into "$A" --dry-run
    deep=$OUTPUT
    gb clone --into "$A" --dry-run --depth 4
    check "clone: a folder below the levels that are searched is refused" "got: $deep; with --depth 4: $OUTPUT" \
        "$( contains "$deep" "it is too deep: repositories are searched 3 levels below" && contains "$OUTPUT" "a/b/c/extra" && echo 0 || echo 1 )"
    git config --global --unset gh-batch.lab.folder
    git config --global gh-batch.LAB.skip true
    : > "$GH_STUB_DIR/calls"
    gb clone --into "$A" --dry-run --verbose
    check "clone: gh-batch.OWNER.skip leaves an organisation out, and GitHub is not asked for it" "got: $OUTPUT; calls: $(cat "$GH_STUB_DIR/calls")" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "2 repositories of me and guild on GitHub" && contains "$OUTPUT" "the organisation Lab is left out by gh-batch.Lab.skip" && ! contains "$(cat "$GH_STUB_DIR/calls")" "repo list Lab" && echo 0 || echo 1 )"
    gb clone --into "$A" --dry-run Lab
    check "clone: an organisation left out is still read when it is named" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "3 repositories of Lab on GitHub" && contains "$OUTPUT" "extra" && echo 0 || echo 1 )"

    world
    account me
    organisation Lab
    listed me mine
    listed Lab tool
    listed Lab data
    listed Lab more
    listed Lab other
    mkdir -p "$A/team"
    git clone -q "https://github.com/Lab/tool" "$A/team/tool"
    git clone -q "https://github.com/Lab/data" "$A/team/under-another-name"
    git clone -q "https://github.com/Lab/other" "$A/other"
    gb clone --into "$A" --yes
    check "clone: without a setting, the folder where most clones of the organisation are" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -d "$A/team/more/.git" ] && [ ! -e "$A/Lab" ] && [ ! -e "$A/more" ] && echo 0 || echo 1 )"
    listed Lab extra
    gb clone --into "$A" --dry-run --by-owner --only extra
    check "clone --by-owner: the name of the owner, wherever its clones are" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Lab/extra" && ! contains "$OUTPUT" "team/extra" && echo 0 || echo 1 )"

    world
    account me
    organisation Lab
    listed me mine
    listed Lab tool
    listed Lab data
    git clone -q "https://github.com/me/mine" "$A/mine"
    git -C "$A/mine" remote add upstream "https://github.com/Lab/tool"
    gb clone --into "$A" --yes
    check "clone: a fork that names a repository of the organisation does not decide its folder" "got rc=$RC: $(entries "$A"): $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -d "$A/Lab/data/.git" ] && [ "$(entries "$A")" = "Lab mine " ] && [ "$(entries "$A/Lab")" = "data " ] && contains "$OUTPUT" "1 cloned" && echo 0 || echo 1 )"
    listed Lab -dash
    asked '-dash\ny\n' clone --into "$A" --only=-dash
    check "clone: a folder whose name begins with a dash is kept in a form that git accepts" "got rc=$RC: $OUTPUT; settings: $(settings)" \
        "$( [ "$RC" -eq 0 ] && [ -d "$A/-dash/-dash/.git" ] && [ "$(git config --global gh-batch.Lab.folder)" = "./-dash" ] && echo 0 || echo 1 )"
    listed Lab again
    gb clone --into "$A" --yes
    check "clone: and it is read back as the same folder" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -d "$A/-dash/again/.git" ] && echo 0 || echo 1 )"
fi

if describe "clone: the question about the folder of an organisation"; then
    world
    account me
    listed me mine
    organisation Lab "Laboratory of Waves"
    organisation guild
    listed Lab tool
    listed guild craft
    asked 'ee\n-\ny\n' clone --into "$A"
    check "clone: the folder is asked for, under the name that the organisation shows" "got rc=$RC: $OUTPUT" \
        "$( contains "$OUTPUT" "1 repository of the organisation Laboratory of Waves (Lab) is missing here." && contains "$OUTPUT" "Folder for the organisation under $A [Lab], or - to leave it out:" && contains "$OUTPUT" "1 repository of the organisation guild is missing here." && echo 0 || echo 1 )"
    check "clone: the answer is the folder, and a minus sign leaves the organisation out" "got rc=$RC: $(entries "$A"): $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -d "$A/ee/tool/.git" ] && [ -d "$A/mine/.git" ] && [ "$(entries "$A")" = "ee mine " ] && contains "$OUTPUT" "2 repositories of me and Lab on GitHub" && contains "$OUTPUT" "2 cloned" && echo 0 || echo 1 )"
    check "clone: both answers are kept in the settings of git, and shown" "settings: $(settings); got: $OUTPUT" \
        "$( [ "$(git config --global gh-batch.Lab.folder)" = "ee" ] && [ "$(git config --global gh-batch.guild.skip)" = "true" ] && contains "$OUTPUT" "(kept: git config --global gh-batch.Lab.folder ee)" && contains "$OUTPUT" "(kept: git config --global gh-batch.guild.skip true)" && echo 0 || echo 1 )"
    listed Lab later
    asked 'y\n' clone --into "$A"
    check "clone: the question does not return" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && ! contains "$OUTPUT" "Folder for the organisation" && [ -d "$A/ee/later/.git" ] && [ ! -e "$A/guild" ] && echo 0 || echo 1 )"

    world
    account me
    organisation Lab
    listed me mine
    listed Lab tool
    listed Lab data
    mkdir -p "$A/team"
    git clone -q "https://github.com/Lab/tool" "$A/team/tool"
    asked '\ny\n' clone --into "$A"
    check "clone: Enter takes the folder proposed, the one where the clones already are" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "[team], or - to leave it out:" && [ -d "$A/team/data/.git" ] && [ "$(git config --global gh-batch.Lab.folder)" = "team" ] && echo 0 || echo 1 )"

    world
    account me
    organisation Lab
    listed me mine
    listed Lab tool
    asked "../out\\n/somewhere/else\\n.hidden\\n$A/fine/place\\ny\\n" clone --into "$A"
    check "clone: a folder outside the destination, or hidden, is refused and asked for again" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "This folder cannot be used: it leaves $A." && contains "$OUTPUT" "it lies outside $A." && contains "$OUTPUT" "a hidden folder" && [ -d "$A/fine/place/tool/.git" ] && [ ! -e "$WORLD/out" ] && [ "$(git config --global gh-batch.Lab.folder)" = "fine/place" ] && echo 0 || echo 1 )"

    world
    account me
    organisation Lab
    listed me mine
    listed Lab tool
    asked '' clone --into "$A"
    check "clone: without an answer nothing is done and nothing is kept" "got rc=$RC: $OUTPUT; settings: $(settings)" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Nothing was done." && [ -z "$(entries "$A")" ] && [ -z "$(settings)" ] && echo 0 || echo 1 )"
    gb clone --into "$A" --dry-run
    dry=$OUTPUT
    gb clone --into "$A"
    check "clone: a dry run, and a run without a terminal, ask nothing" "dry run: $dry; without a terminal, rc=$RC: $OUTPUT" \
        "$( ! contains "$dry" "Folder for the organisation" && contains "$dry" "Lab/tool" && [ "$RC" -eq 2 ] && ! contains "$OUTPUT" "Folder for the organisation" && [ -z "$(settings)" ] && echo 0 || echo 1 )"
    asked 'lab\nn\n' clone --into "$A"
    check "clone: the folder is kept even when the list is then declined" "got rc=$RC: $OUTPUT; found: $(entries "$A")" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Nothing was done." && [ -z "$(entries "$A")" ] && [ "$(git config --global gh-batch.Lab.folder)" = "lab" ] && echo 0 || echo 1 )"

    world
    account me
    organisation Lab
    listed me mine
    listed Lab tool
    mkdir -p "$A/x"
    git clone -q "https://github.com/Lab/tool" "$A/x/tool"
    asked 'y\n' clone --into "$A"
    check "clone: an organisation with nothing missing is not asked about" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && ! contains "$OUTPUT" "Folder for the organisation" && [ -d "$A/mine/.git" ] && [ -z "$(settings)" ] && echo 0 || echo 1 )"

    # An interrupt while a question waits. The questions come before
    # anything is changed, so the run may end there; a bash older than 4
    # hands the signal over only when the line is complete, hence the line
    # that follows a late answer.
    for which in folder confirmation; do
        world
        account me
        listed me mine
        if [ "$which" = "folder" ]; then
            organisation Lab
            listed Lab tool
        fi
        mkfifo "$WORLD/keyboard"
        export GH_BATCH_TTY=1
        set -m
        "$GB" clone --into "$A" < "$WORLD/keyboard" > "$WORLD/bg.out" 2>&1 &
        BG_PID=$!
        set +m
        unset GH_BATCH_TTY
        exec 9> "$WORLD/keyboard"
        n=0
        while [ "$n" -lt 100 ] && ! grep -q -E 'leave it out|Proceed' "$WORLD/bg.out" 2>/dev/null; do
            sleep 0.1
            n=$((n + 1))
        done
        kill -INT -- "-$BG_PID" 2>/dev/null
        n=0
        while [ "$n" -lt 30 ] && kill -0 "$BG_PID" 2>/dev/null; do
            sleep 0.1
            n=$((n + 1))
        done
        late=0
        if kill -0 "$BG_PID" 2>/dev/null; then
            late=1
            printf '\n' >&9
        fi
        ended=1
        wait_bg 10 && ended=0
        exec 9>&-
        prompt=0
        if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
            { [ "$late" -eq 0 ] && [ "$RC" -eq 130 ]; } || prompt=1
        fi
        check "clone: an interrupt at the question of the $which ends the run, with nothing done" "ended=$ended late=$late rc=$RC: $OUTPUT; found: $(entries "$A"); settings: $(settings)" \
            "$( [ "$ended" -eq 0 ] && [ "$prompt" -eq 0 ] && { [ "$RC" -eq 130 ] || [ "$RC" -eq 0 ]; } && contains "$OUTPUT" "Nothing was done." && [ -z "$(entries "$A")" ] && [ -z "$(settings)" ] && echo 0 || echo 1 )"
    done
fi

if describe "clone: an organisation that GitHub does not give"; then
    world
    account me
    listed me mine
    organisation closed
    organisation Lab
    listed Lab tool
    gb clone --into "$A" --yes
    check "clone: an organisation that cannot be listed is named, and the others are cloned" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && contains "$OUTPUT" "the organisation closed is left out: GitHub did not give its repositories" && [ -d "$A/mine/.git" ] && [ -d "$A/Lab/tool/.git" ] && echo 0 || echo 1 )"
    printf 'gh: Resource not accessible by personal access token (HTTP 403)\n' > "$GH_STUB_DIR/orgs.refused"
    gb clone --into "$B" --yes
    check "clone: when the organisations cannot be listed, the account is still cloned" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "warning: GitHub did not give the organisations of me" && [ "$(entries "$B")" = "mine " ] && echo 0 || echo 1 )"
fi

if describe "line: clone reads the whole account, the names go to the others"; then
    world
    account me
    listed me alpha
    listed me gamma
    git clone -q "https://github.com/me/alpha" "$A/alpha"
    git config --global gh-batch.root "$A"
    printf 'mine\n' >> "$A/alpha/readme.txt"
    gb_in "$WORLD" clone status --yes alpha
    check "line: clone brings what is missing, then status looks at the name alone" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -f "$A/gamma/readme.txt" ] && contains "$OUTPUT" "1 cloned" && contains "$OUTPUT" "gh-batch status: 1 repository" && contains "$OUTPUT" "alpha" && echo 0 || echo 1 )"
    listed me delta
    gb_in "$WORLD" clone status --yes alpah
    check "line: a misspelt name stops the line before the clone" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 2 ] && [ ! -e "$A/delta" ] && echo 0 || echo 1 )"
    asked_in "$WORLD" 'n\n' clone status alpha
    check "line: a clone declined ends the line" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "Nothing was done." && ! contains "$OUTPUT" "gh-batch status:" && [ ! -e "$A/delta" ] && echo 0 || echo 1 )"
fi

# --- list --manifest and clone --manifest ----------------------------------------------
if describe "manifest: the layout of one machine is rebuilt on another"; then
    world
    server one
    server two
    server three
    clone_to "$A" one
    mkdir -p "$A/group/sub"
    clone_to "$A" two "group/sub/second name"
    clone_to "$A" three
    git -C "$A/three" checkout -q -b work
    commit "$A/three" w.txt "w" "Work"
    git -C "$A/three" push -q -u origin work
    git init -q "$A/lonely"
    commit "$A/lonely" f.txt "f" "Alone"
    OUTPUT=$("$GB" list --manifest "$A" 2>"$WORLD/list.err"); RC=$?
    printf '%s\n' "$OUTPUT" > "$WORLD/layout.tsv"
    check "list --manifest: one line per repository with a remote" "got: $OUTPUT; warnings: $(cat "$WORLD/list.err")" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "group/sub/second name${TAB}$SRV/two.git${TAB}main" && contains "$OUTPUT" "three${TAB}$SRV/three.git${TAB}work" && ! contains "$OUTPUT" "lonely$TAB" && contains "$(cat "$WORLD/list.err")" "lonely has no remote" && echo 0 || echo 1 )"
    clone_to "$B" one
    OUTPUT=$(GH_BATCH_HIDE=gh "$GB" clone --manifest "$WORLD/layout.tsv" --into "$B" --yes 2>&1); RC=$?
    check "clone --manifest: the missing ones return to their folders, without gh" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -f "$B/group/sub/second name/readme.txt" ] && [ -d "$B/three/.git" ] && contains "$OUTPUT" "2 cloned" && contains "$OUTPUT" "1 already under" && echo 0 || echo 1 )"
    check "clone --manifest: each repository is on the branch of the layout" "three is on $(git -C "$B/three" symbolic-ref --short HEAD)" \
        "$( [ "$(git -C "$B/three" symbolic-ref --short HEAD)" = "work" ] && [ -f "$B/three/w.txt" ] && echo 0 || echo 1 )"
    printf '../escape\t%s\tmain\n' "$SRV/one.git" > "$WORLD/bad.tsv"
    gb clone --manifest "$WORLD/bad.tsv" --into "$B" --yes
    check "clone --manifest: a folder outside the destination is refused" "got rc=$RC: $OUTPUT" \
        "$( [ ! -e "$WORLD/escape" ] && contains "$OUTPUT" "leaves the destination" && echo 0 || echo 1 )"
    gb clone --manifest "$WORLD/layout.tsv" --into "$B" --yes me
    check "clone: owners and a layout file together are a usage error" "got rc=$RC" "$( [ "$RC" -eq 2 ] && echo 0 || echo 1 )"
fi

# --- log -----------------------------------------------------------------------------
if describe "log: the commits of a period"; then
    world
    repo busy
    repo idle
    repo other
    commit "$A/busy" a.txt "a" "First thing of the day"
    commit "$A/busy" b.txt "b" "Second thing of the day"
    git -C "$A/busy" checkout -q -b side
    commit "$A/busy" c.txt "c" "Work on a side branch"
    git -C "$A/busy" checkout -q main
    GIT_AUTHOR_EMAIL="someone@example.org" GIT_AUTHOR_NAME="Someone Else" \
        git -C "$A/other" commit -q --allow-empty -m "Commit of a colleague"
    GIT_AUTHOR_DATE="2020-01-01T10:00:00" GIT_COMMITTER_DATE="2020-01-01T10:00:00" \
        git -C "$A/idle" commit -q --allow-empty -m "An old commit"
    gb log "$A"
    check "log: today's own commits, every local branch, oldest first" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "First thing of the day" && contains "$OUTPUT" "Work on a side branch" && ! contains "$OUTPUT" "colleague" && ! contains "$OUTPUT" "An old commit" && contains "$OUTPUT" "3 commits in 1 repository today" && echo 0 || echo 1 )"
    first=$(printf '%s\n' "$OUTPUT" | grep -n "First thing" | cut -d: -f1)
    second=$(printf '%s\n' "$OUTPUT" | grep -n "Second thing" | cut -d: -f1)
    check "log: the order is the order of the work" "lines $first and $second" \
        "$( [ "$first" -lt "$second" ] && echo 0 || echo 1 )"
    gb log --all-authors "$A"
    check "log --all-authors: the colleague appears, with the name" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Commit of a colleague" && contains "$OUTPUT" "(Someone Else)" && echo 0 || echo 1 )"
    gb log --author someone@example.org "$A"
    check "log --author: one author only" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Commit of a colleague" && ! contains "$OUTPUT" "First thing" && echo 0 || echo 1 )"
    gb log --since 2019-12-01 --until 2020-02-01 "$A"
    check "log --since --until: a period of the past, with the dates" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "An old commit" && contains "$OUTPUT" "2020-01-01" && ! contains "$OUTPUT" "First thing" && echo 0 || echo 1 )"
    gb log --porcelain "$A"
    check "log --porcelain: time, path, hash, author, subject" "got: $OUTPUT" \
        "$( [ "$(printf '%s\n' "$OUTPUT" | wc -l | tr -d ' ')" = 3 ] && contains "$OUTPUT" "${TAB}$A/busy${TAB}" && contains "$OUTPUT" "${TAB}Test Author${TAB}First thing of the day" && echo 0 || echo 1 )"
    gb log --only idle "$A"
    check "log: a day without commits says so" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "No commit today" && echo 0 || echo 1 )"
fi

# --- exec ----------------------------------------------------------------------------
if describe "exec: a command in every repository"; then
    world
    repo one
    repo two
    repo "with space"
    printf 'edit\n' >> "$A/two/readme.txt"
    commit "$A/one" x.txt "x" "Local work"
    gb exec --in "$A" -- git rev-parse --abbrev-ref HEAD
    check "exec: the output of each repository under its name" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ "$(printf '%s\n' "$OUTPUT" | grep -c '^        main$')" = 3 ] && contains "$OUTPUT" "3 ok" && echo 0 || echo 1 )"
    # shellcheck disable=SC2016  # the command of exec expands its own variables
    OUTPUT=$(cd "$A" && "$GB" exec sh -c 'printf "%s|%s\n" "$GH_BATCH_NAME" "$(basename "$PWD")"' 2>&1); RC=$?
    check "exec: without --, the command starts at its first word; it runs inside the repository" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "with space|with space" && contains "$OUTPUT" "one|one" && echo 0 || echo 1 )"
    gb exec --in "$A" --dirty -- git status --short
    check "exec --dirty: only the repositories with pending changes" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "M readme.txt" && contains "$OUTPUT" "1 repository" || contains "$OUTPUT" "1 ok" && ! contains "$OUTPUT" "  ok            one " && echo 0 || echo 1 )"
    gb exec --in "$A" --ahead --porcelain -- true
    check "exec --ahead: only the repositories with commits to push" "got: $OUTPUT" \
        "$( [ "$(printf '%s\n' "$OUTPUT" | wc -l | tr -d ' ')" = 1 ] && [ "$(st one)" = "ok" ] && echo 0 || echo 1 )"
    # shellcheck disable=SC2016
    gb exec --in "$A" -- sh -c 'test "$GH_BATCH_NAME" != two'
    check "exec: a failure is reported with its status, and counts" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && contains "$OUTPUT" "exit status 1" && contains "$OUTPUT" "Needs you: two" && contains "$OUTPUT" "2 ok" && echo 0 || echo 1 )"
    gb exec --in "$A" -- true
    check "exec: a silent success is only counted" "got: $OUTPUT" \
        "$( ! contains "$OUTPUT" "  ok   " && contains "$OUTPUT" "3 ok" && echo 0 || echo 1 )"
    gb exec --in "$A" -- no-such-program-anywhere
    check "exec: a command that does not exist" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && contains "$OUTPUT" "not found" && echo 0 || echo 1 )"
    started=$SECONDS
    gb exec --in "$A" --timeout 1 --only one -- sleep 30
    check "exec --timeout: a command that lasts is stopped" "got rc=$RC after $((SECONDS - started)) s: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && [ $((SECONDS - started)) -lt 15 ] && contains "$OUTPUT" "stopped" && echo 0 || echo 1 )"
    gb exec --in "$A"
    check "exec: without a command, a usage error" "got rc=$RC" "$( [ "$RC" -eq 2 ] && echo 0 || echo 1 )"
fi

# --- doctor ---------------------------------------------------------------------------
if describe "doctor: what is wrong in the repositories"; then
    world
    repo healthy
    repo midmerge
    repo stashed
    repo secret
    repo topic
    repo aged
    commit "$A/midmerge" readme.txt "mine" "Mine"
    git -C "$A/midmerge" checkout -q -b side HEAD~1
    commit "$A/midmerge" readme.txt "theirs" "Theirs"
    git -C "$A/midmerge" checkout -q main
    git -C "$A/midmerge" merge -q side >/dev/null 2>&1
    printf 'wip\n' >> "$A/stashed/readme.txt"
    git -C "$A/stashed" stash -q
    git -C "$A/secret" remote set-url origin "https://user:hunter2secret@example.invalid/x.git"
    git -C "$A/topic" checkout -q -b unpublished
    printf 'old\n' > "$A/aged/old.txt"
    touch -t 202001010000 "$A/aged/old.txt"
    git init -q "$A/lonely"
    commit "$A/lonely" f.txt "f" "Alone"
    mkdir -p "$A/papers"
    printf 'draft\n' > "$A/papers/draft.tex"
    printf 'loose\n' > "$A/loose.txt"
    mkdir -p "$A/.gh-batch-clone.left.999999"
    remember healthy midmerge stashed secret topic aged lonely
    gb doctor --offline "$A"
    check "doctor: problems are an unfinished merge and a password in an address" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 1 ] && contains "$OUTPUT" "problem: a merge is in progress" && contains "$OUTPUT" "problem: the address of the remote origin holds a password" && contains "$OUTPUT" "Needs you:${nl}  - midmerge (problem)${nl}  - secret (problem)" && echo 0 || echo 1 )"
    check "doctor: the password itself is never printed" "it was printed" \
        "$( ! contains "$OUTPUT" "hunter2secret" && echo 0 || echo 1 )"
    check "doctor: warnings for a stash, a branch that follows nothing, old pending work, no remote" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "warning: 1 stash" && contains "$OUTPUT" "the branch unpublished follows no branch" && contains "$OUTPUT" "pending, the oldest since" && contains "$OUTPUT" "no remote: the repository exists on this machine only" && echo 0 || echo 1 )"
    check "doctor: around the repositories" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "papers holds no git repository" && contains "$OUTPUT" "1 file directly in" && contains "$OUTPUT" "leftover of an interrupted clone" && echo 0 || echo 1 )"
    check "doctor: a healthy repository is only counted" "got: $OUTPUT" \
        "$( ! contains "$OUTPUT" "  healthy  " && contains "$OUTPUT" "1 healthy" && echo 0 || echo 1 )"
    check "doctor: nothing is changed by the examination" "a repository changed" \
        "$( untouched healthy midmerge stashed secret topic aged lonely && echo 0 || echo 1 )"
    gb doctor --offline --only healthy --only stashed "$A"
    check "doctor: warnings alone leave the exit status at 0" "got rc=$RC" "$( [ "$RC" -eq 0 ] && echo 0 || echo 1 )"
    gb doctor --offline --days 100000 --only aged "$A"
    check "doctor --days: the age from which pending work is reported" "got: $OUTPUT" \
        "$( ! contains "$OUTPUT" "the oldest since" && echo 0 || echo 1 )"
fi

if describe "doctor: what GitHub says of the remotes"; then
    world
    account me
    listed me kept
    listed me renamed
    listed me frozen
    listed me deleted
    for r in kept renamed frozen deleted; do
        git clone -q "https://github.com/me/$r" "$A/$r"
    done
    git -C "$A/renamed" remote set-url origin "https://github.com/me/old-name"
    mkdir -p "$GH_STUB_DIR/repos/me"
    printf 'me/kept\037false\n' > "$GH_STUB_DIR/repos/me/kept"
    printf 'Lab/New-Name\037false\n' > "$GH_STUB_DIR/repos/me/old-name"
    printf 'me/frozen\037true\n' > "$GH_STUB_DIR/repos/me/frozen"
    gb doctor "$A"
    check "doctor: a moved repository, with the command that corrects its address" "got rc=$RC: $OUTPUT" \
        "$( contains "$OUTPUT" "the remote origin moved on GitHub to Lab/New-Name: git remote set-url origin https://github.com/Lab/New-Name" && echo 0 || echo 1 )"
    check "doctor: an archived repository, and one that GitHub does not know" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "me/frozen is archived" && contains "$OUTPUT" "GitHub does not know me/deleted" && [ "$RC" -eq 1 ] && echo 0 || echo 1 )"
    : > "$GH_STUB_DIR/calls"
    gb doctor --offline "$A"
    check "doctor --offline: GitHub is not asked" "calls: $(cat "$GH_STUB_DIR/calls")" \
        "$( [ ! -s "$GH_STUB_DIR/calls" ] && [ "$RC" -eq 0 ] && echo 0 || echo 1 )"
fi

# --- forks: the gap with the original ------------------------------------------------
if describe "fetch, status and doctor: how far a fork stands from its original"; then
    world
    repo proj
    repo level
    as_github proj
    as_github level
    mkdir -p "$GH_STUB_DIR/forks" "$GH_STUB_DIR/compare/Up" "$GH_STUB_DIR/compare/Other" "$GH_STUB_DIR/base/Up" "$GH_STUB_DIR/base/Other" "$GH_STUB_DIR/repos/owner"
    printf 'owner/proj\037Up/proj\nowner/level\037Other/level\n' > "$GH_STUB_DIR/forks/owner"
    printf 'main\n' > "$GH_STUB_DIR/base/Up/proj"
    printf 'main\n' > "$GH_STUB_DIR/base/Other/level"
    printf '2\0373\n' > "$GH_STUB_DIR/compare/Up/proj"
    printf '0\0370\n' > "$GH_STUB_DIR/compare/Other/level"
    gb fetch "$A"
    check "fetch: the section Forks names both gaps and the command that offers the commits" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Forks:${nl}  - proj: the original Up/proj has 3 commits that this fork lacks, and this fork has 2 that the original lacks${nl}      to offer them: gh pr create --repo Up/proj --head owner:main" && ! contains "$OUTPUT" "level: " && echo 0 || echo 1 )"
    check "fetch: GitHub was asked once for the forks of the owner" "calls: $(cat "$GH_STUB_DIR/calls")" \
        "$( [ "$(grep -c 'repo list owner --fork' "$GH_STUB_DIR/calls")" = 1 ] && echo 0 || echo 1 )"
    : > "$GH_STUB_DIR/calls"
    gb status "$A"
    check "status: the forks as fetch last saw them, without asking GitHub" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Forks, as fetch or doctor saw them today:${nl}  - proj: the original Up/proj has 3 commits that this fork lacks" && ! contains "$OUTPUT" "(seen " && [ ! -s "$GH_STUB_DIR/calls" ] && echo 0 || echo 1 )"
    cp "$GH_BATCH_STATE_DIR/forks.tsv" "$WORLD/forks.saved"
    printf '%s\tOther/level\towner:main\t0\t5\t2026-01-02\n' "$A/level" >> "$GH_BATCH_STATE_DIR/forks.tsv"
    gb status "$A"
    check "status: forks seen on different days, each with its day" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Forks, as fetch or doctor last saw them:" && contains "$OUTPUT" "this fork lacks, and this fork has 2 that the original lacks (seen today)" && contains "$OUTPUT" "level: the original Other/level has 5 commits that this fork lacks (seen on 2 January 2026)" && echo 0 || echo 1 )"
    cp "$WORLD/forks.saved" "$GH_BATCH_STATE_DIR/forks.tsv"
    printf 'owner/proj\037false\037Up/proj\037main\n' > "$GH_STUB_DIR/repos/owner/proj"
    printf 'owner/level\037false\n' > "$GH_STUB_DIR/repos/owner/level"
    printf '1\0370\n' > "$GH_STUB_DIR/compare/Up/proj"
    gb doctor "$A"
    check "doctor: the fork is compared with its original" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "Forks:${nl}  - proj: this fork has 1 commit that its original Up/proj lacks${nl}      to offer it: gh pr create --repo Up/proj --head owner:main" && echo 0 || echo 1 )"
    gb fetch --offline "$A"
    check "fetch --offline: nothing is said of the forks" "got: $OUTPUT" \
        "$( ! contains "$OUTPUT" "Forks:" && echo 0 || echo 1 )"
fi

# --- tidy: the backups and the kept files of past runs ------------------------------
if describe "tidy: what is older than a month goes, after one confirmation"; then
    world
    repo old
    git -C "$A/old" update-ref refs/gh-batch/before-pull/main/20200101-120000 HEAD
    git -C "$A/old" update-ref refs/gh-batch/before-reset/main/20200102-120000 HEAD
    mkdir -p "$A/old/.git/gh-batch/kept/20200101-120000"
    printf 'old copy\n' > "$A/old/.git/gh-batch/kept/20200101-120000/notes.txt"
    today=$(date '+%Y%m%d')
    git -C "$A/old" update-ref "refs/gh-batch/before-pull/main/$today-120000" HEAD
    mkdir -p "$A/old/.git/gh-batch/kept/$today-120000"
    printf 'recent copy\n' > "$A/old/.git/gh-batch/kept/$today-120000/notes.txt"
    gb doctor --offline "$A"
    check "doctor: the backups and kept files are listed, with the oldest" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "3 backups and 2 folders of kept files that gh-batch keeps here, the oldest from 1 January 2020" && contains "$OUTPUT" "gh-batch tidy removes those older than a month" && echo 0 || echo 1 )"
    gb tidy --dry-run "$A"
    check "tidy --dry-run: the old ones are listed, nothing goes" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "remove 2 backups and 1 folder of kept files, the oldest from 1 January 2020" && contains "$OUTPUT" "before-pull/main/20200101-120000" && contains "$OUTPUT" "Nothing was changed (dry run)." && [ "$(backups "$A/old" | wc -l | tr -d ' ')" = 3 ] && [ -d "$A/old/.git/gh-batch/kept/20200101-120000" ] && echo 0 || echo 1 )"
    gb tidy "$A" < /dev/null
    check "tidy: without a terminal, the run needs --yes" "got rc=$RC" \
        "$( [ "$RC" -eq 2 ] && [ "$(backups "$A/old" | wc -l | tr -d ' ')" = 3 ] && echo 0 || echo 1 )"
    gb tidy --yes "$A"
    check "tidy --yes: the old ones go, the recent ones stay" "got: $OUTPUT; refs: $(backups "$A/old")" \
        "$( contains "$OUTPUT" "removed 2 backups and 1 folder of kept files" && [ "$(backups "$A/old" | wc -l | tr -d ' ')" = 1 ] && contains "$(backups "$A/old")" "before-pull/main/$today-120000" && [ ! -d "$A/old/.git/gh-batch/kept/20200101-120000" ] && [ "$(cat "$A/old/.git/gh-batch/kept/$today-120000/notes.txt")" = "recent copy" ] && echo 0 || echo 1 )"
    gb tidy --yes --days 0 "$A"
    check "tidy --days 0: everything that the tool kept goes" "refs: $(backups "$A/old")" \
        "$( [ -z "$(backups "$A/old")" ] && [ ! -d "$A/old/.git/gh-batch" ] && echo 0 || echo 1 )"
fi

# --- completion and help ---------------------------------------------------------------
if describe "completion: scripts for bash and zsh, help for every command"; then
    world
    gb completion bash
    printf '%s\n' "$OUTPUT" > "$WORLD/completion.bash"
    check "completion bash: a script that bash accepts" "got rc=$RC" \
        "$( [ "$RC" -eq 0 ] && bash -n "$WORLD/completion.bash" && contains "$OUTPUT" "complete -o filenames -F _gh_batch gh-batch" && echo 0 || echo 1 )"
    repo alpha
    server gamma
    mkdir -p "$A/group" "$WORLD/bin"
    clone_to "$A" gamma "group/gamma"
    ln -s "$GB" "$WORLD/bin/gh-batch"
    git config --global gh-batch.root "$A"
    offered() {
        # offered WORD...: what the bash completion offers for the line
        # "gh-batch WORD...", typed in an empty folder
        (cd "$WORLD" && PATH="$WORLD/bin:$PATH" bash -c '. "$1"; shift; COMP_WORDS=(gh-batch "$@"); COMP_CWORD=$#; _gh_batch; printf "%s\n" "${COMPREPLY[@]}"' _ "$WORLD/completion.bash" "$@" 2>&1)
    }
    check "completion bash: after the commands, the names of the repositories" "got: $(offered pull commit push al)" \
        "$( [ "$(offered pull commit push al)" = "alpha" ] && echo 0 || echo 1 )"
    check "completion bash: a longer name is offered by its last part too" "got: $(offered status ga)" \
        "$( [ "$(offered status ga)" = "gamma" ] && echo 0 || echo 1 )"
    check "completion bash: the other commands of a line" "got: $(offered commit pu | tr '\n' ' ')" \
        "$( [ "$(offered commit pu | sort | tr '\n' ' ')" = "pull push " ] && echo 0 || echo 1 )"
    check "completion bash: the options of every command of the line" "got: $(offered pull commit --me)" \
        "$( contains "$(offered pull commit --me)" "--message" && echo 0 || echo 1 )"
    gb completion zsh
    check "completion zsh: a compdef script" "got rc=$RC" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "#compdef gh-batch" && echo 0 || echo 1 )"
    if command -v zsh >/dev/null 2>&1; then
        printf '%s\n' "$OUTPUT" > "$WORLD/completion.zsh"
        check "completion zsh: a script that zsh reads" "zsh -n refused it" \
            "$( zsh -n "$WORLD/completion.zsh" && echo 0 || echo 1 )"
    fi
    gb completion fish
    check "completion: another shell is a usage error" "got rc=$RC" "$( [ "$RC" -eq 2 ] && echo 0 || echo 1 )"
    all=0
    for c in pull push commit sync reset clone status fetch log exec doctor list config completion; do
        gb help "$c"
        if [ "$RC" -ne 0 ] || ! contains "$OUTPUT" "gh-batch $c"; then
            all=1
            printf '     help %s gave rc=%s\n' "$c" "$RC"
        fi
        gb "$c" --help
        [ "$RC" -eq 0 ] || all=1
        contains "$(./gh-batch help 2>/dev/null || "$GB" help)" "  $c " || { all=1; printf '     %s is missing from the list of commands\n' "$c"; }
    done
    check "help: every command has its page and its line in the list" "see above" "$all"
fi

# --- invariants of the source ----------------------------------------------------------
if describe "source: what the program must never contain"; then
    world
    # The program names no destructive git command. The words are assembled
    # here so that this test does not find itself.
    hard="reset --""hard"
    forced="push --""force"
    all=0
    for word in "$hard" "$forced" "--force-with-lease" "stash drop" "stash clear" "clean -f" "branch -D" "checkout -f" "--no-verify"; do
        if grep -n -F -- "$word" "$GB" >/dev/null; then
            all=1
            printf '     the source contains: %s\n' "$word"
        fi
    done
    check "source: no forced push, no hard reset, no cleaning, no skipped hook" "see above" "$all"
    all=0
    for construct in 'declare -A' 'mapfile' 'readarray' 'wait -n' 'local -n' 'coproc' '|&' '&>>' ';;&' 'BASHPID' 'EPOCHSECONDS'; do
        if grep -n -F -- "$construct" "$GB" >/dev/null; then
            all=1
            printf '     the source uses a construct newer than bash 3.2: %s\n' "$construct"
        fi
    done
    if grep -n -E '\$\{[A-Za-z_]+(,,|\^\^)\}' "$GB" >/dev/null; then
        all=1
        printf '     the source changes the case of a variable, which bash 3.2 cannot\n'
    fi
    check "source: nothing newer than bash 3.2" "see above" "$all"
    check "source: the version of the help is the version of the program" "they differ" \
        "$( contains "$("$GB" --version)" "$(sed -n 's/^GH_BATCH_VERSION="\(.*\)"$/\1/p' "$GB")" && echo 0 || echo 1 )"
fi

# --- the installer ---------------------------------------------------------------------
if describe "install: copy, link and removal"; then
    world
    prefix="$WORLD/prefix"
    OUTPUT=$("$ROOT/install.sh" --prefix "$prefix" 2>&1); RC=$?
    check "install: the program and its completions are placed" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -x "$prefix/bin/gh-batch" ] && [ ! -L "$prefix/bin/gh-batch" ] && [ -s "$prefix/share/bash-completion/completions/gh-batch" ] && [ "$("$prefix/bin/gh-batch" --version)" = "$("$GB" --version)" ] && echo 0 || echo 1 )"
    OUTPUT=$("$ROOT/install.sh" --prefix "$prefix" --uninstall 2>&1); RC=$?
    check "install --uninstall: they are removed" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ ! -e "$prefix/bin/gh-batch" ] && [ ! -e "$prefix/share/bash-completion/completions/gh-batch" ] && echo 0 || echo 1 )"
    OUTPUT=$("$ROOT/install.sh" --prefix "$prefix" --link 2>&1); RC=$?
    check "install --link: the command is a link to the checkout" "got rc=$RC: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && [ -L "$prefix/bin/gh-batch" ] && [ "$("$prefix/bin/gh-batch" --version)" = "$("$GB" --version)" ] && echo 0 || echo 1 )"
    OUTPUT=$("$ROOT/install.sh" --nosuchoption 2>&1); RC=$?
    check "install: an unknown option is refused" "got rc=$RC" "$( [ "$RC" -ne 0 ] && echo 0 || echo 1 )"
fi

# --- output ------------------------------------------------------------------
if describe "output: quiet, verbose and colour"; then
    world
    repo same
    repo behind
    clash fight
    commit "$B/behind" n.txt "n" "News"
    publish "$B/behind"
    gb pull --quiet --dry-run "$A"
    check "output: --quiet prints nothing when nothing needs the user" "got: $OUTPUT" \
        "$( [ -z "$OUTPUT" ] || contains "$OUTPUT" "fight" && ! contains "$OUTPUT" "behind  " && echo 0 || echo 1 )"
    gb fetch --verbose "$A"
    check "output: --verbose shows the repositories that are up to date" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "up to date" && contains "$OUTPUT" "same" && echo 0 || echo 1 )"
    gb fetch --color always "$A"
    esc=$(printf '\033')
    check "output: --color always colours, the default does not when piped" "no escape found" \
        "$( contains "$OUTPUT" "${esc}[" && echo 0 || echo 1 )"
    gb fetch "$A"
    check "output: no colour in a pipe" "an escape was found" \
        "$( ! contains "$OUTPUT" "${esc}[" && echo 0 || echo 1 )"
    gb fetch --color always --verbose "$A"
    check "output: on a terminal that is not UTF-8 the states carry letters" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "- up to date" && contains "$OUTPUT" "v behind" && contains "$OUTPUT" "x diverged" && echo 0 || echo 1 )"
    OUTPUT=$(LC_ALL=C.UTF-8 "$GB" fetch --color always --verbose "$A" 2>&1); RC=$?
    check "output: on a UTF-8 terminal they carry signs" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "· up to date" && contains "$OUTPUT" "↓ behind" && contains "$OUTPUT" "⇅ diverged" && contains "$OUTPUT" "Needs you:" && echo 0 || echo 1 )"
    gb fetch --color always --verbose --porcelain "$A"
    check "output: --porcelain stays plain whatever the colour" "got: $OUTPUT" \
        "$( ! contains "$OUTPUT" "${esc}[" && contains "$OUTPUT" "diverged${TAB}" && echo 0 || echo 1 )"
    nl=$(printf '\n_'); nl=${nl%_}
    gb pull --only same "$A"
    check "output: one blank line between the header and the summary" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "1 up to date" && ! contains "$OUTPUT" "$nl$nl$nl" && echo 0 || echo 1 )"
    gb doctor --offline --only same "$A"
    check "output: the same for the health check" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "1 healthy" && ! contains "$OUTPUT" "$nl$nl$nl" && echo 0 || echo 1 )"
    gb status "$A"
    check "output: status says when the last pull was made" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "status: 3 repositories under $A${nl}last pull today at " && echo 0 || echo 1 )"
    gb fetch --verbose "$A"
    check "output: several states are a list, and what needs the user stands apart" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "3 repositories:${nl}  - 1 up to date${nl}  - 1 behind${nl}  - 1 diverged${nl}${nl}Needs you: fight (diverged)." && echo 0 || echo 1 )"
    OUTPUT=$(COLUMNS=60 "$GB" fetch --color always "$A" 2>&1); RC=$?
    plain=$(printf '%s\n' "$OUTPUT" | sed "s/${esc}\[[0-9;]*m//g")
    longest=$(printf '%s\n' "$plain" | grep -v 'repositories under' | awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }')
    check "output: on a terminal a long message goes on under its column" "longest line $longest: $plain" \
        "$( [ "$longest" -le 60 ] && contains "$plain" "x diverged" && echo 0 || echo 1 )"
    check "output: the first line opens with the program and its command in a band" "got: $OUTPUT" \
        "$( contains "$OUTPUT" "${esc}[1;7;34m gh-batch fetch ${esc}[0m 3 repositories under" && echo 0 || echo 1 )"
    OUTPUT=$(COLUMNS=60 "$GB" fetch "$A" 2>&1); RC=$?
    longest=$(printf '%s\n' "$OUTPUT" | awk '/fight/ { if (length($0) > m) m = length($0) } END { print m + 0 }')
    check "output: a pipe gets whole lines, whatever COLUMNS says" "longest line of fight $longest: $OUTPUT" \
        "$( [ "$longest" -gt 60 ] && echo 0 || echo 1 )"
    gb config
    check "config: the settings and their source" "got: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "diverged" && contains "$OUTPUT" "default" && echo 0 || echo 1 )"
    git config --global gh-batch.very-long-org-name.folder "very-long-org-name-folder-path"
    OUTPUT=$(LC_ALL=C.UTF-8 "$GB" config --color always 2>&1); RC=$?
    plain=$(printf '%s\n' "$OUTPUT" | sed "s/${esc}\[[0-9;]*m//g")
    check "config: styled output shows headers and keeps long values aligned" "got: $plain" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "${esc}[" && contains "$plain" "SETTING" && contains "$plain" "very-long-org-name in very-long-org-name-folder-path  git config" && echo 0 || echo 1 )"
    git config --global --unset gh-batch.very-long-org-name.folder
    OUTPUT=$(LC_ALL=C.UTF-8 "$GB" help --color always 2>&1); RC=$?
    check "help: --color always styles the help banner and sections" "got: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && contains "$OUTPUT" "${esc}[1;7;34m gh-batch " && contains "$OUTPUT" "COMMANDS" && echo 0 || echo 1 )"
    gb help
    check "help: piped help stays plain" "got: $OUTPUT" \
        "$( [ "$RC" -eq 0 ] && ! contains "$OUTPUT" "${esc}[" && echo 0 || echo 1 )"
    OUTPUT=$(LC_ALL=C.UTF-8 "$GB" fetch --color always "$A" 2>&1); RC=$?
    plain=$(printf '%s\n' "$OUTPUT" | sed "s/${esc}\[[0-9;]*m//g")
    check "output: --color always without COLUMNS keeps messages on one line and shows column headers" "got: $plain" \
        "$( contains "$plain" "STATE" && contains "$plain" "REPOSITORY" && contains "$plain" "behind" && printf '%s\n' "$plain" | grep -q 'behind.*1 new commit' && echo 0 || echo 1 )"
    commit "$A/same" long.txt "x" "A deliberately long commit subject that wraps cleanly across lines without ever duplicating text"
    OUTPUT=$(LC_ALL=C.UTF-8 COLUMNS=55 "$GB" log --color always "$A" 2>&1); RC=$?
    plain=$(printf '%s\n' "$OUTPUT" | sed "s/${esc}\[[0-9;]*m//g")
    dups=$(printf '%s\n' "$plain" | grep -c 'duplicating')
    check "output: wrapped log subject uses tree elbow and never duplicates continuation text" "dups=$dups: $plain" \
        "$( [ "$RC" -eq 0 ] && [ "$dups" -eq 1 ] && contains "$plain" "╰ " && echo 0 || echo 1 )"
    OUTPUT=$(LC_ALL=C.UTF-8 "$GB" fetch status --color always "$A" 2>&1); RC=$?
    plain=$(printf '%s\n' "$OUTPUT" | sed "s/${esc}\[[0-9;]*m//g")
    check "output: chained commands show step badges on styled terminals" "got: $plain" \
        "$( contains "$plain" "[1/2]" && contains "$plain" "[2/2]" && echo 0 || echo 1 )"
fi

# ---------------------------------------------------------------------------

printf '\n%d passed, %d failed' "$PASS" "$FAIL"
[ "$SKIP" -gt 0 ] && printf ', %d groups skipped by the filter' "$SKIP"
printf '\n'
if [ "$FAIL" -gt 0 ]; then
    printf '\nFailed:%s\n' "$FAILED_NAMES"
    exit 1
fi
exit 0
