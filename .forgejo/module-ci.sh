#!/usr/bin/env bash
# Generic KernelSU module release pipeline (identical in every module repo).
#
#   module-ci.sh build <workdir>    no forge token: merge upstream, build the zip
#                                   (the build runs as an unprivileged user)
#   module-ci.sh release <workdir>  forge token: version + updateJson into the zip,
#                                   draft -> upload -> download back and verify ->
#                                   push merge -> publish -> commit update.json
# The release step runs this script and the config as fetched from the dispatched
# commit, never the copies in the build workspace. Any failure before publish
# deletes the draft (one whose create reply was lost: found by its exact tag in
# the draft list, deleted only when it is the one match). The merge with
# upstream is pushed to main right before the publish call, so a failure before
# that push pushes nothing, and a failed publish leaves the merge on main
# (without a release).
#
# Per-repo settings: .forgejo/module-ci.conf (sourced shell)
#   UPSTREAM_URL, UPSTREAM_BRANCH   upstream merged into main ("" = none)
#   ZIP_PREFIX                      release zip name prefix
#   VERSION_CODE_FLOOR              lowest versionCode allowed to release
#   VERSION_CODE_OFFSET             added to the built versionCode (default 0); a result at or
#                                   below the last released one (main's update.json, the
#                                   published releases) becomes that one + 1
#   UPDATE_JSON_PATH                update.json path in main (default .forgejo/update.json)
#   SYNC_ROOT_PROP                  fork-owned module.prop in main kept at the released version
#                                   (an upstream merge that conflicts only in its version= /
#                                   versionCode= lines or in UPDATE_JSON_PATH keeps main's side)
#                                   (with an upstream, the release is named after upstream's
#                                   version, not after this file's last release)
#   CHANGELOG_PATH                  changelog file in the tree ("" = none)
#   build()                         runs in the tree, leaves the module zip at "$OUT/module.zip"
#   prebuilt()                      instead of merge + build: puts an upstream release zip at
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

MODE="${1:?mode}"; WORK="$(cd "${2:?workdir}" && pwd)"
: "${SERVER_URL:?}" "${REPOSITORY:?}" "${BASE_SHA:?}"
BUILD_UID=1000
OUT="$WORK/.ci-out"
export GIT_AUTHOR_NAME="Ivan Angelov" GIT_AUTHOR_EMAIL="ivangotoy@gmail.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
prop_get() { sed -n "s/^$1=//p" "$2" | head -n1 | tr -d '\r'; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
sedq() { printf '%s' "$1" | sed 's/[\\|&]/\\&/g'; }  # text for the replacement of a s|...|...| command
jget() { python3 -I -c 'import json,sys;d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d[int(k)] if k.isdigit() else d[k]
print(d)' "$1"; }
pack_paths() { (cd "$WORK" && zip -qr9 -X "$OUT/module.zip" "$@" -x '*/.gitkeep'); }
# $OUT as a folder of its own, not a link the build user or a merged tree put in its place
out_dir() { if [ -L "$OUT" ] || [ ! -d "$OUT" ]; then die "$OUT is not a directory"; fi; }
# build step, as root after the build user ran: desc never through a link it planted
put_desc() {
    if [ -f "$OUT/upstream-desc" ] && [ ! -L "$OUT/upstream-desc" ]; then DESC="$(head -n1 "$OUT/upstream-desc")"; fi
    rm -f "$OUT/desc"
    printf '%s\n' "$DESC" > "$OUT/desc"
}
# ci_merge_tree OURS THEIRS - the tree of merging THEIRS into OURS, as git merges it. A
# conflict only in what the release commit writes is resolved to OURS' side:
# UPDATE_JSON_PATH as a whole, and in SYNC_ROOT_PROP the version= / versionCode= lines
# (the file is merged again with both sides' and the base's lines set to OURS' values, so
# THEIRS' other changes to it stay). Prints nothing and fails on any other conflict, and
# on a SYNC_ROOT_PROP conflict when OURS and THEIRS have several merge bases. The build
# step merges with it, the release step checks the built merge against it.
ci_merge_tree() {
    local out tree mb tmp f mode blob v vc e rc=0 mrc=0
    out="$(git merge-tree --write-tree --no-messages --name-only "$1" "$2")" || mrc=$?
    if [ "$mrc" = 0 ]; then printf '%s\n' "$out" | head -n1; return 0; fi
    # 1 = conflicts; anything else is no merge at all (an older git refuses --write-tree)
    if [ "$mrc" != 1 ]; then log "git merge-tree --write-tree failed (exit $mrc; it needs git 2.38 or newer)"; return 1; fi
    tree="$(printf '%s\n' "$out" | head -n1)"
    [[ "$tree" =~ ^[0-9a-f]{40}$ ]] || return 1
    tmp="$(mktemp -d)" || return 1
    GIT_INDEX_FILE="$tmp/index" git read-tree "$tree" || rc=1
    while [ "$rc" = 0 ] && IFS= read -r f; do
        [ -n "$f" ] || continue
        mode="$(git ls-tree "$1" -- "$f" | cut -d' ' -f1)"
        case "$mode" in 100644|100755) ;; *) rc=1; break ;; esac
        if [ "$f" = "$UPDATE_JSON_PATH" ]; then
            blob="$(git rev-parse "$1:$f")" || { rc=1; break; }
        elif [ -n "$SYNC_ROOT_PROP" ] && [ "$f" = "$SYNC_ROOT_PROP" ]; then
            # one merge base only: with several (criss-cross merges) git merges against their
            # merge, and the file merged here would depend on which one git happens to name
            mb="$(git merge-base --all "$1" "$2")" || { rc=1; break; }
            if [ "$(printf '%s\n' "$mb" | grep -c .)" != 1 ]; then
                log "several merge bases (criss-cross merges): $f is not merged keeping main's side by itself"
                rc=1; break
            fi
            if ! { git show "$1:$f" > "$tmp/ours" && git show "$mb:$f" > "$tmp/base" && git show "$2:$f" > "$tmp/theirs"; }; then rc=1; break; fi
            v="$(prop_get version "$tmp/ours")"; vc="$(prop_get versionCode "$tmp/ours")"; e=""
            [ -z "$v" ] || e="s|^version=.*|version=$(sedq "$v")|;"
            [ -z "$vc" ] || e="$e s|^versionCode=.*|versionCode=$(sedq "$vc")|"
            sed -i -E "$e" "$tmp/base" "$tmp/theirs" || { rc=1; break; }
            git merge-file -q -p "$tmp/ours" "$tmp/base" "$tmp/theirs" > "$tmp/merged" || { rc=1; break; }
            blob="$(git hash-object -w "$tmp/merged")" || { rc=1; break; }
        else
            rc=1; break
        fi
        GIT_INDEX_FILE="$tmp/index" git update-index --cacheinfo "$mode,$blob,$f" || rc=1
    done < <(printf '%s\n' "$out" | tail -n +2 | LC_ALL=C sort -u)
    if [ "$rc" = 0 ]; then tree="$(GIT_INDEX_FILE="$tmp/index" git write-tree)" || rc=1; fi
    rm -rf "$tmp"
    [ "$rc" = 0 ] && printf '%s\n' "$tree"
}
load_conf() {
    UPSTREAM_URL="" UPSTREAM_BRANCH="" ZIP_PREFIX="${REPOSITORY#*/}" VERSION_CODE_FLOOR=0 VERSION_CODE_OFFSET=0
    UPDATE_JSON_PATH=".forgejo/update.json" SYNC_ROOT_PROP="" CHANGELOG_PATH=""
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
    printf '.ci-out/\n.ci-home/\n' >> .git/info/exclude
    SRC_SHA="$BASE_SHA" UP_SHA="" DESC=""
    if ! declare -F prebuilt >/dev/null && [ -n "$UPSTREAM_URL" ]; then
        log "merging $UPSTREAM_URL $UPSTREAM_BRANCH"
        git fetch -q "$UPSTREAM_URL" "$UPSTREAM_BRANCH"
        UP_SHA="$(git rev-parse FETCH_HEAD)"
        UP_NAME="${UPSTREAM_URL#https://github.com/}"; UP_NAME="${UP_NAME%.git}"
        if git merge-base --is-ancestor "$UP_SHA" HEAD; then
            log "upstream $UP_SHA already merged"
        else
            MSG="Merge $UP_NAME $UPSTREAM_BRANCH ${UP_SHA:0:12}"
            if ! git merge -q --no-ff --no-edit -m "$MSG" "$UP_SHA"; then
                # a conflict only in the lines the release commit writes: main's side (ci_merge_tree)
                git merge --abort
                TREE="$(ci_merge_tree "$BASE_SHA" "$UP_SHA")" || die "merge conflict with upstream $UP_SHA: resolve by hand"
                git checkout -q -B main "$(git commit-tree "$TREE" -p "$BASE_SHA" -p "$UP_SHA" -m "$MSG")"
                log "merge conflict only in the release-written lines: main's side kept"
            fi
        fi
        SRC_SHA="$(git rev-parse HEAD)"
        DESC="$UP_NAME@$UPSTREAM_BRANCH ${UP_SHA:0:12}"
    fi
    out_dir
    # a merged tree may track links in .ci-out: root writes fresh files, never through one
    rm -f "$OUT/merge.bundle" "$OUT/src"
    [ "$SRC_SHA" = "$BASE_SHA" ] || git bundle create -q "$OUT/merge.bundle" "$BASE_SHA..main"
    printf '%s\n%s\n' "$SRC_SHA" "$UP_SHA" > "$OUT/src"
    mkdir -p "$WORK/.ci-home"
    chown -R "$BUILD_UID:$BUILD_UID" "$WORK" "$OUT"
    log "building $SRC_SHA as uid $BUILD_UID"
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
    setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -1 2>/dev/null || true
    [ "${build_rc:-0}" = 0 ] || die "build failed"
    out_dir
    [ -f "$OUT/module.zip" ] || die "build left no $OUT/module.zip"
    put_desc
    log "build done"
    exit 0
fi

[ "$MODE" = release ] || die "unknown mode $MODE"
: "${RELEASE_TOKEN:?}" "${RUN_NUMBER:?}"
# the token stays a shell variable only (the header file, auth()): no child
# (curl, git, python3, unzip) gets it in its environment
export -n RELEASE_TOKEN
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
# last_vc - the highest versionCode released so far: main's UPDATE_JSON_PATH (none = 0, an
# object without versionCode = 0, anything else that is not a whole number fails) and the
# "versionCode N" line this script writes into every release body (published releases, all
# pages; a list that cannot be read fails). Runs in the release clone.
last_vc() {
    local m=0 p page r
    if git cat-file -e "HEAD:$UPDATE_JSON_PATH" 2>/dev/null; then
        m="$(git show "HEAD:$UPDATE_JSON_PATH" | python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit("not JSON")
if not isinstance(d,dict): sys.exit("not a JSON object")
v=d.get("versionCode",0)
if type(v) is not int or v<0: sys.exit("versionCode %r is not a whole number" % (v,))
print(v)')" || { log "$UPDATE_JSON_PATH on main: unreadable"; return 1; }
    fi
    for p in $(seq 1 100); do
        page="$(api GET "/releases?draft=false&limit=50&page=$p")" || { log "release list page $p: no answer"; return 1; }
        r="$(printf '%s' "$page" | python3 -I -c 'import json,re,sys
l=json.load(sys.stdin)
if not isinstance(l,list): sys.exit("not a list")
v=[int(x) for r in l if isinstance(r,dict) and r.get("draft") is False for x in re.findall(r"(?m)^versionCode ([0-9]+)\r?$", r.get("body") or "")]
print(len(l), max(v, default=0))')" || { log "release list page $p: unreadable"; return 1; }
        [ "${r#* }" -le "$m" ] || m="${r#* }"
        if [ "${r% *}" = 0 ]; then printf '%s\n' "$m"; return 0; fi
    done
    log "release list: more than 100 pages"; return 1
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
out_dir; regular "$OUT/src"; regular "$OUT/desc"; regular "$OUT/module.zip"
{ read -r SRC_SHA; read -r UP_SHA; } < "$OUT/src"
DESC="$(head -c 200 "$OUT/desc" | head -n1 | tr -cd '[:print:]')"
[[ "$SRC_SHA" =~ ^[0-9a-f]{40}$ ]] || die "bad source sha"
# upstream's tip, kept by sha: the bundle fetch below rewrites FETCH_HEAD
MERGES=0 UP_TIP=""; ! declare -F prebuilt >/dev/null && [ -n "$UPSTREAM_URL" ] && MERGES=1
if [ "$MERGES" = 1 ]; then git fetch -q "$UPSTREAM_URL" "$UPSTREAM_BRANCH"; UP_TIP="$(git rev-parse FETCH_HEAD)"; fi
BUILT_MERGE=0
if [ "$SRC_SHA" != "$BASE_SHA" ]; then
    BUILT_MERGE=1
    [[ "$UP_SHA" =~ ^[0-9a-f]{40}$ ]] || die "bad upstream sha"
    git merge-base --is-ancestor "$UP_SHA" "$UP_TIP" || die "$UP_SHA is not on upstream $UPSTREAM_BRANCH"
    regular "$OUT/merge.bundle"
    git fetch -q "$OUT/merge.bundle" "main:refs/ci/merge"
    [ "$(git rev-parse refs/ci/merge)" = "$SRC_SHA" ] || die "bundle tip differs from the built sha"
    [ "$(git rev-parse "$SRC_SHA^1") $(git rev-parse "$SRC_SHA^2")" = "$BASE_SHA $UP_SHA" ] || die "merge parents differ"
    [ "$(ci_merge_tree "$BASE_SHA" "$UP_SHA")" = "$(git rev-parse "$SRC_SHA^{tree}")" ] || die "merge tree differs"
    [ -z "$(git log --format=%B -1 "$SRC_SHA" | grep -iE 'co-authored|generated')" ] || die "trailer in merge message"
fi
# the code's version: main's SYNC_ROOT_PROP names the last release (the release commit
# writes it), so with an upstream merged into main the version is upstream's, read at the
# newest upstream commit in the built tree (not from src: the build user can write it).
# A built merge: its upstream parent, checked above. Else the merge base with upstream's
# tip; upstream may have moved since the build and merged a commit of main, and with
# several merge bases git names one by commit time: then the release stops (a new run
# merges the new tip and takes the first way)
UP_VERSION=""
if [ "$MERGES" = 1 ] && [ -n "$SYNC_ROOT_PROP" ]; then
    if [ "$BUILT_MERGE" = 1 ]; then UP_BASE=$UP_SHA
    else
        UP_BASE="$(git merge-base --all "$UP_TIP" "$SRC_SHA" || true)"
        [ "$(printf '%s\n' "$UP_BASE" | grep -c .)" -le 1 ] || die "upstream $UPSTREAM_BRANCH has several merge bases with $SRC_SHA (it moved during the run): dispatch the release again"
    fi
    if [ -n "$UP_BASE" ] && git show "$UP_BASE:$SYNC_ROOT_PROP" > "$REL/up.prop" 2>/dev/null; then
        UP_VERSION="$(prop_get version "$REL/up.prop")"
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
UPDATE_URL="$SERVER_URL/$REPOSITORY/raw/branch/main/$UPDATE_JSON_PATH"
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

# push the merge (fast-forward only), publish at the built commit
if [ "$SRC_SHA" != "$BASE_SHA" ]; then
    log "pushing merge $SRC_SHA"
    git_auth push -q origin "$SRC_SHA:refs/heads/main" || die "push of the merge failed (main moved?)"
fi
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"draft":False,"target_commitish":sys.argv[1]}))' "$SRC_SHA")"
api PATCH "/releases/$RELEASE_ID" -H 'Content-Type: application/json' -d "$REQ" >/dev/null
PUBLISHED=1
TAG_SHA="$(api GET "/tags/$TAG" | jget commit.sha)"
[ "$TAG_SHA" = "$SRC_SHA" ] || die "published tag $TAG points at $TAG_SHA, expected $SRC_SHA"
for i in 1 2 3 4 5; do curl -fsSL --connect-timeout 30 --max-time 600 -o "$REL/anon.zip" "$ZIP_URL" && break; sleep 5; done
[ "$(sha "$REL/anon.zip")" = "$ZIP_SHA" ] || die "anonymous download of $ZIP_URL differs"
log "published $TAG"

# update.json (and the fork-owned module.prop) in main
git_auth fetch -q origin main
git checkout -q -B main FETCH_HEAD
mkdir -p "$(dirname "$UPDATE_JSON_PATH")"
python3 -I - "$UPDATE_JSON_PATH" "$VERSION" "$VC" "$ZIP_URL" "$CHANGELOG_URL" <<'PY'
import json, sys
path, version, vc, zip_url, changelog = sys.argv[1:]
with open(path, "w") as f:
    f.write(json.dumps({"version": version, "versionCode": int(vc), "zipUrl": zip_url, "changelog": changelog}, indent=2) + "\n")
PY
git add -- "$UPDATE_JSON_PATH"
if declare -F release_files >/dev/null; then
    RELEASE_FILES="" ZIP_SIZE="$(stat -c %s "$ZIP")"
    release_files
    for f in $RELEASE_FILES; do git add -- "$f"; done
fi
if [ -n "$SYNC_ROOT_PROP" ]; then
    sed -i -E "s|^version=.*|version=$(sedq "$VERSION")|; s|^versionCode=.*|versionCode=$VC|; s|^updateJson=.*|updateJson=$(sedq "$UPDATE_URL")|" "$SYNC_ROOT_PROP"
    git add -- "$SYNC_ROOT_PROP"
fi
git commit -q -m "update.json: $VERSION (versionCode $VC)"
git_auth push -q origin HEAD:refs/heads/main || die "push of update.json failed"
got=""
for i in 1 2 3 4 5; do
    got="$(curl -fsS --connect-timeout 30 --max-time 600 "$UPDATE_URL" | jget versionCode || true)"
    [ "$got" = "$VC" ] && break; sleep 5
done
[ "$got" = "$VC" ] || die "$UPDATE_URL answers versionCode '$got', expected $VC"
log "done: $UPDATE_URL -> $TAG"
