#!/usr/bin/env bash
# Generic KernelSU module release pipeline (each module repo keeps its own copy).
#
#   module-ci.sh build <workdir>    no forge token: check that main holds upstream,
#                                   build the zip (as an unprivileged user)
#   module-ci.sh release <workdir>  forge token: version + updateJson into the zip,
#                                   draft -> upload -> download back and verify ->
#                                   publish -> commit update.json
# The release step runs this script and the config as fetched from the dispatched
# commit, never the copies in the build workspace. Any failure before publish
# deletes the draft (one whose create reply was lost: found by its exact tag in
# the draft list, deleted only when it is the one match). Upstream is never
# merged here: the build stops when upstream has commits the dispatched commit
# does not hold (merge and review them in main first), so a release ships only
# what main holds.
#
# Per-repo settings: .forgejo/module-ci.conf (sourced shell)
#   UPSTREAM_URL, UPSTREAM_BRANCH   upstream that main must hold already ("" = none)
#   ZIP_PREFIX                      release zip name prefix
#   VERSION_CODE_FLOOR              lowest versionCode allowed to release
#   VERSION_CODE_OFFSET             added to the built versionCode (default 0); a result at or
#                                   below the last released one (main's update.json, the
#                                   published releases) becomes that one + 1
#   UPDATE_JSON_PATH                update.json path in main (default .forgejo/update.json)
#   SYNC_ROOT_PROP                  fork-owned module.prop in main kept at the released version
#                                   (with an upstream, the release is named after upstream's
#                                   version, not after this file's last release)
#   CHANGELOG_PATH                  changelog file in the tree ("" = none); its section headed
#                                   "... after <last released version>" goes into the release body
#   RELEASE_NOTES_PATH              file in main ("" = none) the update.json commit writes that
#                                   section to; update.json's changelog then names that file on
#                                   main (the manager's update dialog shows only this release's
#                                   notes). Unset, or no such section: the whole CHANGELOG_PATH
#                                   at the released commit, as before
#   build()                         runs in the tree, leaves the module zip at "$OUT/module.zip"
#   prebuilt()                      instead of build: puts an upstream release zip at
#                                   "$OUT/module.zip" and a one-line source note in "$OUT/upstream-desc"
#   release_files()                 optional, release step: writes extra fork-only files for the
#                                   update.json commit (in-app update feeds) and lists them in
#                                   RELEASE_FILES; sees VERSION VC TAG ZIP_NAME ZIP_URL ZIP_SHA ZIP_SIZE
#                                   BUILT_VERSION SRC_SHA BODY CHANGELOG_URL UPDATE_URL
set -euo pipefail
# git has no timeout of its own: a fetch/clone/push whose server stops sending fails after
# 60 s below 1 KiB/s instead of holding the runner until the job timeout (values set by the
# caller are kept)
export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1024}" GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-60}"

# bash hands environment entries whose names are no shell identifier (X-TOKEN=...) to every child
# and cannot unset them: release mode starts once more with those entries removed (names only, never
# values, in argv); MCI_ENV_CLEAN stops a second round
if [ "${1:-}" = release ] && [ -z "${MCI_ENV_CLEAN:-}" ]; then
    MCI_UNSET=()
    while IFS= read -r -d '' e; do
        [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || MCI_UNSET+=("--unset=${e%%=*}")
    done < "/proc/$$/environ"
    [ "${#MCI_UNSET[@]}" -eq 0 ] || exec env "${MCI_UNSET[@]}" MCI_ENV_CLEAN=1 "$BASH" "$0" "$@"
fi
MODE="${1:?mode}"; WORK="$(cd "${2:?workdir}" && pwd)"
: "${SERVER_URL:?}" "${REPOSITORY:?}" "${BASE_SHA:?}"
BUILD_UID=1000
OUT="$WORK/.ci-out"
export GIT_AUTHOR_NAME="Ivan Angelov" GIT_AUTHOR_EMAIL="ivangotoy@gmail.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# first value of a key; the reader takes all its input (head -n1 would leave sed to die of SIGPIPE
# under pipefail on a key with many lines: status 141, no error line)
prop_get() { sed -n "s/^$1=//p" "$2" | sed -n 1p | tr -d '\r'; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
sedq() { printf '%s' "$1" | sed 's/[\\|&]/\\&/g'; }  # text for the replacement of a s|...|...| command
jget() { python3 -I -c 'import json,sys;d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d[int(k)] if k.isdigit() else d[k]
print(d)' "$1"; }
pack_paths() { (cd "$WORK" && zip -qr9 -X "$OUT/module.zip" "$@" -x '*/.gitkeep'); }
# $OUT as a folder of its own, not a link the build user or the tree put in its place
out_dir() { if [ -L "$OUT" ] || [ ! -d "$OUT" ]; then die "$OUT is not a directory"; fi; }
# build step, as root after the build user ran: desc never through a link it planted
put_desc() {
    if [ -f "$OUT/upstream-desc" ] && [ ! -L "$OUT/upstream-desc" ]; then DESC="$(head -n1 "$OUT/upstream-desc")"; fi
    rm -f "$OUT/desc"
    printf '%s\n' "$DESC" > "$OUT/desc"
}
# The runner's file-command files (forgejo-runner/act: the files GITHUB_ENV, GITHUB_PATH, GITHUB_OUTPUT,
# GITHUB_STATE, GITHUB_STEP_SUMMARY and their FORGEJO_ twins name) are created mode 0666 before every step
# and read back after it: a line the build user wrote there (BASH_ENV=..., LD_PRELOAD=..., a PATH entry)
# would reach the release step, which holds the token. While the build user runs they are owner-only
# (root's), and the build step fails if any of them changed. cmd_state: one line per file - device,
# inode, mode, owner, size and sha256
CMD_VARS="GITHUB_ENV GITHUB_PATH GITHUB_OUTPUT GITHUB_STATE GITHUB_STEP_SUMMARY FORGEJO_ENV FORGEJO_PATH FORGEJO_OUTPUT FORGEJO_STATE FORGEJO_STEP_SUMMARY"
cmd_state() {
    local v f
    for v in $CMD_VARS; do
        f="${!v:-}"; [ -n "$f" ] || continue
        if [ -f "$f" ] && [ ! -L "$f" ]; then printf '%s %s %s\n' "$v" "$(stat -c '%d:%i:%a:%u:%s' -- "$f")" "$(sha "$f")"
        else printf '%s gone\n' "$v"; fi
    done
}
cmd_lock() {
    local v f
    # in a runner (it sets GITHUB_ACTIONS) the files must be there to be locked: a step that lost the
    # variables would leave them open
    if [ "${GITHUB_ACTIONS:-}" = true ] || [ "${FORGEJO_ACTIONS:-}" = true ]; then
        [ -n "${GITHUB_ENV:-}" ] && [ -n "${GITHUB_PATH:-}" ] || die "a runner step without GITHUB_ENV / GITHUB_PATH: the build user could write the runner's files unseen"
    fi
    for v in $CMD_VARS; do
        f="${!v:-}"; [ -n "$f" ] || continue
        # a folder the build user could write would let it put another file in place
        [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ] && [ -O "$(dirname "$f")" ] && [ -z "$(find "$(dirname "$f")" -maxdepth 0 -perm /022)" ] ||
            die "$v ($f) is not a regular file of this user in a folder only it can write"
        chmod 600 "$f"
    done
    CMD_STATE="$(cmd_state)"
}
load_conf() {
    UPSTREAM_URL="" UPSTREAM_BRANCH="" ZIP_PREFIX="${REPOSITORY#*/}" VERSION_CODE_FLOOR=0 VERSION_CODE_OFFSET=0
    UPDATE_JSON_PATH=".forgejo/update.json" SYNC_ROOT_PROP="" CHANGELOG_PATH="" RELEASE_NOTES_PATH=""
    . "$1"
}

if [ "$MODE" = build-user ]; then
    # unprivileged part of the build step
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    if declare -F prebuilt >/dev/null; then prebuilt; else build; fi
    exit 0
fi

if [ "$MODE" = build ]; then
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    rm -rf "$OUT"; mkdir -p "$OUT"
    git checkout -q -B main "$BASE_SHA"
    # zip follows a symlink: the module would hold a file from outside the tree
    LINKS="$(git ls-tree -r "$BASE_SHA" | sed -n 's/^120000 [^\t]*\t//p')"
    [ -z "$LINKS" ] || die "symlinks in the tree, nothing built: $LINKS"
    printf '.ci-out/\n.ci-home/\n' >> .git/info/exclude
    DESC=""
    if ! declare -F prebuilt >/dev/null && [ -n "$UPSTREAM_URL" ]; then
        # upstream's commits reach a release only through main, merged and reviewed
        # by hand: one that main does not hold yet stops the build
        log "checking $UPSTREAM_URL $UPSTREAM_BRANCH"
        git fetch -q "$UPSTREAM_URL" "$UPSTREAM_BRANCH"
        UP_SHA="$(git rev-parse FETCH_HEAD)"
        UP_NAME="${UPSTREAM_URL#https://github.com/}"; UP_NAME="${UP_NAME%.git}"
        git merge-base --is-ancestor "$UP_SHA" HEAD ||
            die "upstream $UP_NAME $UPSTREAM_BRANCH has new commits (${UP_SHA:0:12}): merge and review them in main first (main ${BASE_SHA:0:12})"
        log "upstream $UP_SHA already merged"
        DESC="$UP_NAME@$UPSTREAM_BRANCH ${UP_SHA:0:12}"
    fi
    out_dir
    mkdir -p "$WORK/.ci-home"
    chown -R "$BUILD_UID:$BUILD_UID" "$WORK" "$OUT"
    cmd_lock
    log "building $BASE_SHA as uid $BUILD_UID"
    # The build user gets exactly the variables below. The signing secrets go by environment only,
    # never as argv (an `env -i NAME=value` argv is readable in /proc by other local users): take
    # the export off every other variable (not unset: the caller may export a name this script uses,
    # such as WORK, OUT or BUILD_UID), export these with the builtin, and let env(1) drop by name
    # whatever bash cannot un-export (names that are not identifiers, exported functions).
    (   keep=" PATH JAVA_HOME JAVA_HOME_21 JAVA_HOME_26 SIGN_KEYSTORE_B64 SIGN_KEY_ALIAS SIGN_STORE_PASSWORD SIGN_KEY_PASSWORD SERVER_URL REPOSITORY BASE_SHA GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME "
        drop=()
        for v in $(compgen -e); do
            case "$keep" in *" $v "*) ;; *) export -n "$v" 2>/dev/null || drop+=(-u "$v") ;; esac
        done
        while IFS= read -r -d '' e; do
            [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || drop+=(-u "${e%%=*}")
        done < "/proc/$BASHPID/environ"
        export PATH GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME HOME="$WORK/.ci-home" LANG=C.UTF-8 GRADLE_USER_HOME=/ci/gradle \
            JAVA_HOME="${JAVA_HOME:-}" JAVA_HOME_21="${JAVA_HOME_21:-}" JAVA_HOME_26="${JAVA_HOME_26:-}" \
            ANDROID_HOME=/opt/android-sdk ANDROID_SDK_ROOT=/opt/android-sdk \
            SIGN_KEYSTORE_B64="${SIGN_KEYSTORE_B64:-}" SIGN_KEY_ALIAS="${SIGN_KEY_ALIAS:-}" \
            SIGN_STORE_PASSWORD="${SIGN_STORE_PASSWORD:-}" SIGN_KEY_PASSWORD="${SIGN_KEY_PASSWORD:-}" \
            SERVER_URL="$SERVER_URL" REPOSITORY="$REPOSITORY" BASE_SHA="$BASE_SHA" OUT="$OUT"
        exec env ${drop[@]+"${drop[@]}"} setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups \
            bash "$WORK/.forgejo/module-ci.sh" build-user "$WORK"
    ) || build_rc=$?
    # nothing the build user started outlives the build, whether it failed or not
    # With the "--": the kill of procps-ng 4.0.4 (Ubuntu) refuses "-9 -1". A failure stops the step below
    kill_rc=0
    setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -- -1 || kill_rc=$?
    [ "$(cmd_state)" = "$CMD_STATE" ] || die "the build changed the runner's file-command files (GITHUB_ENV, GITHUB_PATH, ...): the release step must not run"
    [ "${build_rc:-0}" = 0 ] || die "build failed"
    [ "$kill_rc" = 0 ] || die "cannot end the processes of the build user (exit $kill_rc): the next step would run beside them"
    out_dir
    [ -f "$OUT/module.zip" ] || die "build left no $OUT/module.zip"
    put_desc
    log "build done"
    exit 0
fi

[ "$MODE" = release ] || die "unknown mode $MODE"
: "${RELEASE_TOKEN:?}" "${RUN_NUMBER:?}"
# the token stays a shell variable only (the header file, auth()): no child
# (curl, git, python3, unzip) gets RELEASE_TOKEN in its environment; git_auth hands
# git the header alone, as GIT_CONFIG_VALUE_<n>, for that one call
# nor does the forge's automatic token (FORGEJO_TOKEN, GITHUB_TOKEN, in every step's environment),
# which is not used here at all: every *TOKEN* variable loses its export
for v in $(compgen -e); do case "$v" in *TOKEN*) export -n "$v" ;; esac; done
API="$SERVER_URL/api/v1/repos/$REPOSITORY"
# The token never goes into argv: curl reads the header from a 0600 file that is removed
# on exit, git gets it through GIT_CONFIG_* environment variables
AUTH_DIR="$(mktemp -d)"
trap 'rm -rf "$AUTH_DIR"' EXIT
AUTH_H="$AUTH_DIR/header"
(umask 077; printf 'Authorization: token %s\n' "$RELEASE_TOKEN" > "$AUTH_H")
auth() { printf 'Authorization: token %s' "$RELEASE_TOKEN"; }
# Only reads are retried: a retried POST/PATCH/DELETE can repeat a change the forge made
api() {
    local m="$1" p="$2" r=""; shift 2
    case "$m" in GET|HEAD) r="--retry 3" ;; esac
    curl -sS --connect-timeout 30 --max-time 600 --fail-with-body $r -X "$m" -H "@$AUTH_H" "$@" "$API$p"
}
http_code() { curl -sS --connect-timeout 30 --max-time 600 -o /dev/null -w '%{http_code}' -H "@$AUTH_H" "$API$1"; }
git_auth() {
    (n="${GIT_CONFIG_COUNT:-0}"
     export GIT_CONFIG_COUNT=$((n + 1)) "GIT_CONFIG_KEY_$n=http.extraHeader" "GIT_CONFIG_VALUE_$n=$(auth)"
     git "$@")
}
# json_vc - the versionCode in main's UPDATE_JSON_PATH (none = 0, an object without versionCode
# = 0, anything else that is not a whole number fails). Runs in the release clone.
json_vc() {
    git cat-file -e "HEAD:$UPDATE_JSON_PATH" 2>/dev/null || { echo 0; return 0; }
    git show "HEAD:$UPDATE_JSON_PATH" | python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit("not JSON")
if not isinstance(d,dict): sys.exit("not a JSON object")
v=d.get("versionCode",0)
if type(v) is not int or v<0: sys.exit("versionCode %r is not a whole number" % (v,))
print(v)' || { log "$UPDATE_JSON_PATH on main: unreadable"; return 1; }
}
# last_vc - the highest versionCode released so far: json_vc and the
# "versionCode N" line this script writes into every release body (published releases, all
# pages; a list that cannot be read fails), read only in the body's first paragraph: the
# lines this script writes, not the changelog text after them. Runs in the release clone.
last_vc() {
    local m p page r
    m="$(json_vc)" || return 1
    for p in $(seq 1 100); do
        page="$(api GET "/releases?draft=false&limit=50&page=$p")" || { log "release list page $p: no answer"; return 1; }
        r="$(printf '%s' "$page" | python3 -I -c 'import json,re,sys
l=json.load(sys.stdin)
if not isinstance(l,list): sys.exit("not a list")
v=[int(x) for r in l if isinstance(r,dict) and r.get("draft") is False for x in re.findall(r"(?m)^versionCode ([0-9]+)\r?$", re.split(r"\r?\n[ \t]*\r?\n", r.get("body") or "", maxsplit=1)[0])]
print(len(l), max(v, default=0))')" || { log "release list page $p: unreadable"; return 1; }
        [ "${r#* }" -le "$m" ] || m="${r#* }"
        if [ "${r% *}" = 0 ]; then printf '%s\n' "$m"; return 0; fi
    done
    log "release list: more than 100 pages"; return 1
}
# notes - the section of CHANGELOG_PATH at SRC_SHA headed "... after <V>", V the version
# main's UPDATE_JSON_PATH names (the last release), up to the next heading or "---", cut
# (at a whole character) where it would take more than 60000 characters JSON-escaped:
# the body goes to python3 and, escaped in the request, to curl as one argument each, and
# Linux refuses one over 128 KiB (a non-ASCII character is 6 escaped, 3 UTF-8 bytes);
# nothing when there is no such section or it cannot be read
notes() {
    local prev
    [ -n "$CHANGELOG_PATH" ] || return 0
    prev="$(git show "HEAD:$UPDATE_JSON_PATH" 2>/dev/null | python3 -I -c 'import json,sys
d=json.load(sys.stdin); v=d.get("version") if isinstance(d,dict) else None
print(v if isinstance(v,str) else "")')" || return 0
    [ -n "$prev" ] || return 0
    git show "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null | python3 -I -c 'import json,re,sys
want=re.compile(r"#{2,6} .* after "+re.escape(sys.argv[1])+r"[ \t]*")
out=None
for line in sys.stdin.read().splitlines():
    if out is None:
        if want.fullmatch(line): out=[line]
    elif re.match(r"#{1,6} |---[ \t]*$", line): break
    else: out.append(line)
if out:
    s="\n".join(out).strip(); n=0
    for i,c in enumerate(s):
        n+=len(json.dumps(c))-2
        if n>60000: s=s[:i]; break
    print(s)' "$prev"
}
# later_release - a release made from a commit of main that SRC_SHA does not hold (nothing when there
# is none). A run started again keeps its commit: after such a release it would publish older code
# under a higher versionCode. Only releases count, not commits that landed since (no phone has those).
# The forge tags the released commit; for a release whose tag was deleted, main's commit of
# UPDATE_JSON_PATH (made on top of the released commit) tells. Runs in the release clone.
later_release() {
    local t u z
    t="$(git for-each-ref --merged HEAD --no-merged "$SRC_SHA" --format='%(refname:short)' 'refs/tags/v*-ci*')" || return 1
    if [ -n "$t" ]; then printf '%s\n' "${t%%$'\n'*}"; return 0; fi
    u="$(git rev-list "$SRC_SHA..HEAD" -- "$UPDATE_JSON_PATH")" || return 1
    for u in $u; do
        z="$(git show "$u:$UPDATE_JSON_PATH" 2>/dev/null | jget zipUrl 2>/dev/null)" || z=""
        z="${z%/*}"; z="${z##*/}"
        # a tag that is there was judged above
        if [ -n "$z" ] && git rev-parse -q --verify "refs/tags/$z" >/dev/null; then continue; fi
        git merge-base --is-ancestor "$u^" "$SRC_SHA" || { printf '%s\n' "${z:-of ${u:0:12}}"; return 0; }
    done
}
# check_pins ZIP - system/bin/wg and awg in ZIP are the ones build.sh of the released commit pins (its
# lines "#   wg  <sha256>" and "#   awg <sha256>"). Only a tree and zip that both hold no such file pass without
check_pins() {
    local f want
    for f in wg awg; do
        git cat-file -e "$SRC_SHA:system/bin/$f" 2>/dev/null || unzip -Z1 "$1" "system/bin/$f" >/dev/null 2>&1 || continue
        want="$(git show "$SRC_SHA:build.sh" | sed -n "s/^#   $f  *\([0-9a-f]*\)\$/\1/p")" || want=""
        [[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "build.sh names no single sha256 for system/bin/$f: nothing published"
        [ "$(unzip -p "$1" "system/bin/$f" | sha256sum | cut -d' ' -f1)" = "$want" ] || die "system/bin/$f in the zip is not the one build.sh pins ($want): nothing published"
    done
}

REL="$(pwd)/rel"
rm -rf "$REL"; mkdir -p "$REL"
git_auth clone -q --branch main "$SERVER_URL/$REPOSITORY.git" "$REL/repo"
cd "$REL/repo"
git cat-file -e "$BASE_SHA^{commit}" && git merge-base --is-ancestor "$BASE_SHA" HEAD || die "base $BASE_SHA not in main"
git show "$BASE_SHA:.forgejo/module-ci.conf" > "$REL/module-ci.conf"
load_conf "$REL/module-ci.conf"

# build results are data owned by the build user: regular files only, checked before use
regular() { [ -f "$1" ] && [ ! -L "$1" ] || die "$1 is not a regular file"; }
out_dir; regular "$OUT/desc"; regular "$OUT/module.zip"
# sed reads to the end: a reader that exits after the first line (head -n1) can kill the writer with
# SIGPIPE, and pipefail would stop the release on it
DESC="$(head -c 200 "$OUT/desc" | sed -n 1p | tr -cd '[:print:]')"
# the build made the dispatched commit itself (no merge): nothing the build user wrote
# names what is released
SRC_SHA="$BASE_SHA"
LATER="$(later_release)" || die "the releases on main cannot be read: nothing published"
[ -z "$LATER" ] || die "release $LATER was made from a later commit than ${SRC_SHA:0:12}: dispatch a new run on main instead of starting this one again"
UPS=0 UP_TIP=""; ! declare -F prebuilt >/dev/null && [ -n "$UPSTREAM_URL" ] && UPS=1
if [ "$UPS" = 1 ]; then git fetch -q "$UPSTREAM_URL" "$UPSTREAM_BRANCH"; UP_TIP="$(git rev-parse FETCH_HEAD)"; fi
# the code's version: main's SYNC_ROOT_PROP names the last release (the release commit
# writes it), so with an upstream merged into main the version is upstream's, read at the
# newest upstream commit main holds: the merge base with upstream's tip. Upstream may
# have moved since the build and merged a commit of main, and with several merge bases
# git names one by commit time: then the release stops
UP_VERSION=""
if [ "$UPS" = 1 ] && [ -n "$SYNC_ROOT_PROP" ]; then
    UP_BASE="$(git merge-base --all "$UP_TIP" "$SRC_SHA" || true)"
    [ "$(printf '%s\n' "$UP_BASE" | grep -c .)" -le 1 ] || die "upstream $UPSTREAM_BRANCH has several merge bases with $SRC_SHA (it moved during the run): dispatch the release again"
    if [ -n "$UP_BASE" ] && git show "$UP_BASE:$SYNC_ROOT_PROP" > "$REL/up.prop" 2>/dev/null; then
        UP_VERSION="$(prop_get version "$REL/up.prop")"
        # it names the release, the tag and update.json, and upstream alone chose this text
        case "$UP_VERSION" in *[!A-Za-z0-9._-]*) die "upstream ${UP_BASE:0:12} has an odd version line: nothing published" ;; esac
    fi
    log "upstream ${UP_BASE:0:12} has version '$UP_VERSION'"
fi
cp "$OUT/module.zip" "$REL/module.zip"

# version and updateJson inside the zip
unzip -p "$REL/module.zip" module.prop > "$REL/built.prop" || die "zip has no module.prop at its root"
BUILT_VERSION="$(prop_get version "$REL/built.prop")"
BUILT_VC="$(prop_get versionCode "$REL/built.prop")"
case "$BUILT_VC" in ''|*[!0-9]*) die "built versionCode '$BUILT_VC' is not a number" ;; esac
VERSION="$(printf '%s' "${UP_VERSION:-$BUILT_VERSION}" | sed -E 's/-(fork|ci)[0-9]+$//')-ci$RUN_NUMBER"
VC=$((BUILT_VC + VERSION_CODE_OFFSET))
[ "$VC" -ge "$VERSION_CODE_FLOOR" ] || die "versionCode $VC is below the floor $VERSION_CODE_FLOOR"
# the updater offers only a versionCode above the installed one: never at or below what
# main's UPDATE_JSON_PATH names or a published release carries (a merge or a hand edit that
# lowered main's module.prop would publish an update nobody is offered)
LAST_VC="$(last_vc)" || die "the last released versionCode cannot be read: nothing published"
if [ "$VC" -le "$LAST_VC" ]; then
    log "versionCode $VC is not above the last released $LAST_VC: $((LAST_VC + 1)) instead"
    VC=$((LAST_VC + 1))
fi
TAG="$(printf '%s' "$VERSION" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^-//; s/-$//')"
case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
ZIP_NAME="$ZIP_PREFIX-$TAG.zip"
MAIN_RAW="$SERVER_URL/$REPOSITORY/raw/branch/main"
UPDATE_URL="$MAIN_RAW/$UPDATE_JSON_PATH"
ZIP_URL="$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME"
CHANGELOG_URL=""
if [ -n "$CHANGELOG_PATH" ] && git cat-file -e "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null; then
    CHANGELOG_URL="$SERVER_URL/$REPOSITORY/raw/commit/$SRC_SHA/$CHANGELOG_PATH"
fi
log "version $VERSION versionCode $VC tag $TAG"

python3 -I - "$REL/module.zip" "$REL/$ZIP_NAME" "$VERSION" "$VC" "$UPDATE_URL" <<'PY'
import hashlib, sys, zipfile
src, dst, version, vc, url = sys.argv[1:]
zin = zipfile.ZipFile(src)
lines, seen = [], set()
for line in zin.read("module.prop").decode().splitlines():
    k = line.split("=", 1)[0]
    if k in ("version", "versionCode", "updateJson"):
        if k in seen:
            continue
        seen.add(k)
        line = f"{k}=" + {"version": version, "versionCode": vc, "updateJson": url}[k]
    lines.append(line)
for k, v in (("version", version), ("versionCode", vc), ("updateJson", url)):
    if k not in seen:
        lines.append(f"{k}={v}")
prop = ("\n".join(lines) + "\n").encode()
# install-time checks that pin module.prop (module.prop.sha256, verify scripts listing
# its sha256) are updated by replacing the old hash wherever an entry holds it
old_h = hashlib.sha256(zin.read("module.prop")).hexdigest().encode()
new_h = hashlib.sha256(prop).hexdigest().encode()
with zipfile.ZipFile(dst, "w") as zout:
    for info in zin.infolist():
        data = zin.read(info)
        if info.filename == "module.prop":
            data = prop
        elif old_h in data:
            data = data.replace(old_h, new_h)
            print(f"==> module.prop hash updated in {info.filename}", file=sys.stderr)
        zi = zipfile.ZipInfo(info.filename, info.date_time)
        zi.compress_type, zi.external_attr, zi.create_system = info.compress_type, info.external_attr, info.create_system
        zout.writestr(zi, data, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
# every <file>.sha256 entry must hold the hash of <file>
z = zipfile.ZipFile(dst)
names = set(z.namelist())
for n in names:
    if n != "module.prop" and old_h != new_h and old_h in z.read(n):
        sys.exit(f"{n} still holds the old module.prop hash")
for n in names:
    if n.endswith(".sha256") and n[:-7] in names:
        want = z.read(n).decode().split()[0].strip()
        got = hashlib.sha256(z.read(n[:-7])).hexdigest()
        if want != got:
            sys.exit(f"sidecar {n} does not match {n[:-7]}")
PY
ZIP="$REL/$ZIP_NAME"
unzip -tq "$ZIP" >/dev/null || die "zip test failed"
check_pins "$ZIP"
[ "$(unzip -p "$ZIP" module.prop | prop_get updateJson /dev/stdin)" = "$UPDATE_URL" ] || die "updateJson not set"
ZIP_SHA="$(sha "$ZIP")"
log "zip $ZIP_NAME sha256 $ZIP_SHA"

RELEASE_ID="" PUBLISHED=0 POST_SENT=0
cleanup() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$RELEASE_ID" ] && [ "$POST_SENT" = 1 ]; then
        # the create POST was sent but its reply (the id) is lost: the forge may hold the draft.
        # Forgejo lists drafts to a writer (draft=true; q matches a substring): delete it only
        # when exactly one draft has exactly this tag; anything else is left (the job fails)
        RELEASE_ID="$(api GET "/releases?draft=true&limit=50&q=$TAG" | python3 -I -c 'import json,sys
m=[r for r in json.load(sys.stdin) if r.get("tag_name")==sys.argv[1] and r.get("draft") is True]
print(m[0]["id"] if len(m)==1 else "")' "$TAG" || true)"
        case "$RELEASE_ID" in *[!0-9]*) RELEASE_ID="" ;; esac
        [ -n "$RELEASE_ID" ] || log "failure: the release POST got no reply and no single draft $TAG was found: check the releases by hand"
    fi
    if [ "$rc" -ne 0 ] && [ -n "$RELEASE_ID" ] && [ "$PUBLISHED" != 1 ]; then
        # a publish PATCH whose reply was lost may still have been applied: delete only a confirmed draft
        draft="$(api GET "/releases/$RELEASE_ID" | jget draft || true)"
        if [ "$draft" = True ]; then
            log "failure before publish: deleting draft release $RELEASE_ID"
            api DELETE "/releases/$RELEASE_ID" >/dev/null || true
        else
            log "failure: release $RELEASE_ID not deleted (draft state '${draft:-unreadable}'): check it by hand"
        fi
    fi
    rm -rf "$AUTH_DIR"
    exit "$rc"
}
trap cleanup EXIT

# draft release, upload, download back, verify
[ "$(http_code "/releases/tags/$TAG")" = 404 ] || die "release $TAG exists (or the check failed)"
[ "$(http_code "/tags/$TAG")" = 404 ] || die "tag $TAG exists (or the check failed)"
BODY="$(printf 'Built by module-release #%s from %s (%s).\nversionCode %s\nsha256 %s  %s\nupdateJson %s' \
    "$RUN_NUMBER" "${SRC_SHA:0:12}" "${DESC:-fork main}" "$VC" "$ZIP_SHA" "$ZIP_NAME" "$UPDATE_URL")"
# this release's changelog section after a blank line (last_vc reads only the lines above it)
NOTES="$(notes)" || NOTES=""
[ -z "$NOTES" ] || BODY="$BODY"$'\n\n'"$NOTES"
# the update dialog shows this section alone: the file the update.json commit writes, named on
# main (a commit cannot name its own sha; a redo below then needs no other URL)
if [ -n "$RELEASE_NOTES_PATH" ] && [ -n "$NOTES" ]; then
    CHANGELOG_URL="$MAIN_RAW/$RELEASE_NOTES_PATH"
fi
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"tag_name":sys.argv[1],"target_commitish":"main","name":sys.argv[2],"body":sys.argv[3],"draft":True}))' "$TAG" "$ZIP_PREFIX $VERSION" "$BODY")"
POST_SENT=1
RELEASE_ID="$(api POST /releases -H 'Content-Type: application/json' -d "$REQ" | jget id)"
log "draft release $RELEASE_ID, uploading $ZIP_NAME"
ASSET_ID="$(api POST "/releases/$RELEASE_ID/assets?name=$ZIP_NAME" -F "attachment=@$ZIP" | jget id)"
ASSET_URL="$(api GET "/releases/$RELEASE_ID/assets/$ASSET_ID" | jget browser_download_url)"
log "downloading back $ASSET_URL"
curl -sSL --connect-timeout 30 --max-time 600 --fail-with-body -H "@$AUTH_H" -o "$REL/back.zip" "$ASSET_URL"
[ "$(sha "$REL/back.zip")" = "$ZIP_SHA" ] || die "downloaded asset sha256 differs"
unzip -tq "$REL/back.zip" >/dev/null || die "downloaded asset fails zip test"

# publish at the built commit
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"draft":False,"target_commitish":sys.argv[1]}))' "$SRC_SHA")"
api PATCH "/releases/$RELEASE_ID" -H 'Content-Type: application/json' -d "$REQ" >/dev/null
PUBLISHED=1
TAG_SHA="$(api GET "/tags/$TAG" | jget commit.sha)"
[ "$TAG_SHA" = "$SRC_SHA" ] || die "published tag $TAG points at $TAG_SHA, expected $SRC_SHA"
for i in 1 2 3 4 5; do curl -fsSL --connect-timeout 30 --max-time 600 -o "$REL/anon.zip" "$ZIP_URL" && break; sleep 5; done
[ "$(sha "$REL/anon.zip")" = "$ZIP_SHA" ] || die "anonymous download of $ZIP_URL differs"
log "published $TAG"

# update.json (and the fork-owned module.prop, the release notes file) in main. main can move
# between the fetch and the push (a push to main while the release ran): the push is then
# refused, so fetch again and redo the commit on the new tip, a bounded number of times. A
# retry that finds these files already on main (an earlier push whose reply was lost) stops
# there.
pushed=0
for attempt in 1 2 3 4 5; do
    git_auth fetch -q origin main
    git checkout -q -B main FETCH_HEAD
    # a newer release may have landed meanwhile: its update.json stays
    MAIN_VC="$(json_vc)" || die "$UPDATE_JSON_PATH on main cannot be read: not changed"
    [ "$MAIN_VC" -le "$VC" ] || die "$UPDATE_JSON_PATH on main names versionCode $MAIN_VC, above this release's $VC: not changed"
    mkdir -p "$(dirname "$UPDATE_JSON_PATH")"
    python3 -I - "$UPDATE_JSON_PATH" "$VERSION" "$VC" "$ZIP_URL" "$CHANGELOG_URL" <<'PY'
import json, sys
path, version, vc, zip_url, changelog = sys.argv[1:]
with open(path, "w") as f:
    f.write(json.dumps({"version": version, "versionCode": int(vc), "zipUrl": zip_url, "changelog": changelog}, indent=2) + "\n")
PY
    git add -- "$UPDATE_JSON_PATH"
    if [ -n "$RELEASE_NOTES_PATH" ] && [ -n "$NOTES" ]; then
        mkdir -p "$(dirname "$RELEASE_NOTES_PATH")"
        printf '%s\n' "$NOTES" > "$RELEASE_NOTES_PATH"
        git add -- "$RELEASE_NOTES_PATH"
    fi
    if declare -F release_files >/dev/null; then
        RELEASE_FILES="" ZIP_SIZE="$(stat -c %s "$ZIP")"
        release_files
        for f in $RELEASE_FILES; do git add -- "$f"; done
    fi
    if [ -n "$SYNC_ROOT_PROP" ]; then
        sed -i -E "s|^version=.*|version=$(sedq "$VERSION")|; s|^versionCode=.*|versionCode=$VC|; s|^updateJson=.*|updateJson=$(sedq "$UPDATE_URL")|" "$SYNC_ROOT_PROP"
        git add -- "$SYNC_ROOT_PROP"
    fi
    if git diff --cached --quiet; then pushed=1; break; fi
    git commit -q -m "update.json: $VERSION (versionCode $VC)"
    if git_auth push -q origin HEAD:refs/heads/main; then pushed=1; break; fi
    log "push of update.json refused (attempt $attempt): fetching main again"
done
[ "$pushed" = 1 ] || die "push of update.json failed"
got=""
for i in 1 2 3 4 5; do
    got="$(curl -fsS --connect-timeout 30 --max-time 600 "$UPDATE_URL" | jget versionCode || true)"
    [ "$got" = "$VC" ] && break; sleep 5
done
[ "$got" = "$VC" ] || die "$UPDATE_URL answers versionCode '$got', expected $VC"
log "done: $UPDATE_URL -> $TAG"
