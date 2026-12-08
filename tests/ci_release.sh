#!/usr/bin/env bash
# WG Shield Arm64 - offline check of the release pipeline (.forgejo/module-ci.sh).
#
#   bash tests/ci_release.sh SCRIPT DIR [TREE]
#
# Runs SCRIPT (module-ci.sh) in release mode against a fake forge: curl is a
# stub that answers the forge API, git is the real one on a local bare repo
# (the forge URL is mapped to it with url.<path>.insteadOf), the token is
# made up, nothing leaves the machine. DIR is a scratch folder (emptied).
# Prints one line per scenario, "<scenario>: <results>"; tests/harness.sh
# compares them.
#   upload_fail   the asset upload fails while the release is a draft
#   patch_lost    the publish PATCH is applied, its reply is lost
#   patch_refused the forge refuses the publish PATCH (HTTP 409): the
#                 release stays a draft and is deleted
#   ok            the whole run: draft, upload, check, publish, update.json
#   post_lost     the release POST is applied, its reply is lost: the draft
#                 is found in the release list (exact tag, draft) and deleted
#   post_lost_two the same, but the list holds two such drafts: none deleted
#   post_lost_nolist  the same, but the list cannot be read: none deleted
#   post_lost_none    the POST was never applied, its reply lost: the list
#                 holds no draft with that tag, none deleted
#   after_publish the run fails after the publish (the tag points at another
#                 commit); the forge still calls it a draft: never deleted,
#                 not even looked at
#   out_link      the build left .ci-out as a link to another folder that
#                 holds valid build results: refused before any forge call
#   links_desc    the build step (mode build: setpriv and chown are stubs,
#                 the build user's bash runs as this user) after a build()
#                 that links upstream-desc to one file and desc to another:
#                 neither is read or written through the link
#   links_out     the same, the build() puts a link to another folder in
#                 place of .ci-out: refused, nothing written there
#   links_merge   the same, the merged upstream tracks .ci-out as a link to
#                 another folder: refused, nothing written there
#   links_merge_in    the same, the merged upstream tracks .ci-out/src and
#                 .ci-out/merge.bundle as links to files: not written through
#   up_version    main has merged an upstream whose module.prop names a newer
#                 version than main's (whose version lines the release commit
#                 writes): the release is named after upstream's version, the
#                 versionCode is main's + VERSION_CODE_OFFSET as always
#   up_version_merge  the same main, the build step merged one more upstream
#                 commit: the version is read at that commit, the merge pushed
#   build_fail    the same, build() fails: the job fails, and the build user's
#                 processes are still killed (the stub records the kill)
#   resolve_ok    the build step merges an upstream that bumped version,
#                 versionCode, name and update.json: the conflict in the lines
#                 the release commit writes keeps main's side, upstream's name
#                 stays; the release passes its check, named after upstream
#   resolve_other the same, plus a conflict in another file: the build stops
#   resolve_prop  the same, plus a conflict in another line of module.prop:
#                 the build stops
#   resolve_tamper    resolve_ok's merge replaced by one with another tree
#                 (upstream's version lines): refused before any forge call
#   resolve_crisscross  main and upstream merged each other, so they have
#                 two merge bases, and conflict in module.prop: the build
#                 stops and says why
#   old_git       resolve_ok's merge with a git that refuses `merge-tree
#                 --write-tree` (before 2.38): the build stops, the log
#                 names the git version needed
#   push_reject   resolve_ok's build, the forge refuses the merge push: the
#                 draft is deleted, nothing published, main unmoved
#   json_reject   the same, the forge refuses only the update.json commit
#                 after the publish: the release stays, the job fails
#   build_env     the build step run with a token and another variable in
#                 its environment: build() sees neither, the listed ones it does
#   up_moved      resolve_ok's build, then upstream merges main's commit before
#                 the release step fetches it (two merge bases, upstream's
#                 commits older): the release is named after the built merge's
#                 upstream parent, not after the base git names by date
#   up_moved_base main had merged upstream already (no merge built), upstream
#                 then merges an older commit of main: two merge bases, the
#                 release stops before any forge call
#   vc_*          the versionCode against the last released one (see there)
#   build         (with TREE, a module source tree) the build step's own
#                 part (build-user) with TREE's module-ci.conf: what the
#                 module zip holds at its top level
set -u
[ $# -ge 2 ] || { echo "usage: bash tests/ci_release.sh SCRIPT DIR [TREE]" >&2; exit 2; }
S=$(readlink -f "$1"); D=$2; TREE=${3:-}
rm -rf "$D"; mkdir -p "$D/bin" "$D/home" "$D/tmp" "$D/seed"
D=$(cd "$D" && pwd)
# the runs below replace HOME: a python3 on PATH that needs the caller's HOME
# (a version manager's shim) is replaced, in $D/bin, by the interpreter it runs
PY=$(python3 -I -c 'import sys; print(sys.executable)' 2>/dev/null)
[ -x "$PY" ] && printf '#!/bin/sh\nexec "%s" "$@"\n' "$PY" > "$D/bin/python3" && chmod 755 "$D/bin/python3"
FORGE=https://forge.example.invalid
BARE="$D/forge.git"

# the repo on the forge: a made-up module and its CI settings
git init -q --bare -b main "$BARE"
mkdir -p "$D/seed/.forgejo"
cat > "$D/seed/.forgejo/module-ci.conf" <<'EOF'
ZIP_PREFIX=demo
VERSION_CODE_FLOOR=1
UPDATE_JSON_PATH=update.json
SYNC_ROOT_PROP=module.prop
build() { :; }
EOF
printf '%s\n' id=demo name=Demo version=1.0-fork2 versionCode=5 updateJson=https://old.example.invalid/update.json > "$D/seed/module.prop"
printf '{}\n' > "$D/seed/update.json"
git -C "$D/seed" init -q -b main
git -C "$D/seed" add -A
git -C "$D/seed" -c user.name=Test -c user.email=test@example.invalid commit -q -m seed
git -C "$D/seed" push -q "$BARE" main
BASE=$(git -C "$D/seed" rev-parse HEAD)
printf '[url "%s"]\n\tinsteadOf = %s/o/r.git\n' "$BARE" "$FORGE" > "$D/gitconfig"

# curl: the forge. State in $CI_FAKE (draft, the uploaded asset, the release's
# tag and target, the request bodies post.json / patch.json, the asset's name),
# every call as "METHOD URL-path" in $CI_FAKE/calls; a call whose arguments
# hold the token is noted as TOKEN-IN-ARGV, one that has RELEASE_TOKEN in its
# environment as a line in $CI_FAKE/env. The asset is public at
# /o/r/releases/download/TAG/NAME once the release is published. An API call
# without the token's header (-H, or -H @file as module-ci.sh sends it) is
# refused (401); every call is noted with its auth in $CI_FAKE/auth. A release
# POST or PATCH body without Content-Type: application/json (curl -d sends it
# form-encoded) is refused (422). An HTTP
# error fails curl (exit 22) only with --fail / --fail-with-body (-f), as
# curl does; without, the error reply is printed and curl exits 0. The release is what the bodies ask for (a draft only
# when the POST says so; the publish PATCH sets draft and target_commitish) and
# its tag exists once it is published, at the commit its target names in
# CI_FAKE_BARE. CI_FAKE_MODE: a scenario name above
cat > "$D/bin/curl" <<'EOF'
#!/bin/sh
F=$CI_FAKE; m=GET; o=""; w=""; fa=""; u=""; d=""; au=no; fail=0; ct=""
for a in "$@"; do case "$a" in *tok-example*) echo TOKEN-IN-ARGV >> "$F/calls" ;; esac; done
[ -n "${RELEASE_TOKEN+x}" ] && echo "curl RELEASE_TOKEN" >> "$F/env"
while [ $# -gt 0 ]; do
    case "$1" in
        -X) m=$2; shift ;;
        -o) o=$2; shift ;;
        -w) w=$2; shift ;;
        -F) fa=$2; shift ;;
        -d) d=$2; shift ;;
        -H) case "$2" in @*) h=$(cat "${2#@}" 2>/dev/null) ;; *) h=$2 ;; esac
            [ "$h" = "Authorization: token tok-example" ] && au=yes
            case "$h" in [Cc]ontent-[Tt]ype:*) ct=${h#*:}; ct=${ct# } ;; esac
            shift ;;
        --connect-timeout|--max-time|--retry) shift ;;
        --fail|--fail-with-body) fail=1 ;;
        --*) : ;;
        -*f*) fail=1 ;;
        -*) : ;;
        *) u=$1 ;;
    esac
    shift
done
p=${u#https://forge.example.invalid}
echo "$m $p" >> "$F/calls"
echo "$m $p auth=$au" >> "$F/auth"
out() { if [ -n "$o" ] && [ "$o" != /dev/null ]; then cat > "$o"; else cat; fi; }
# err CODE: the forge's error reply, as curl hands it on
err() {
    if [ -n "$w" ]; then printf '%s' "$1"; exit 0; fi
    [ "$fail" = 1 ] && exit 22
    printf '{"message": "example error %s"}\n' "$1" | out; exit 0
}
case "$p" in /api/*) [ "$au" = yes ] || err 401 ;; esac
# jf KEY: KEY of the request body, empty when it has none
jf() { printf '%s' "$d" | python3 -I -c 'import json, sys; v = json.load(sys.stdin).get(sys.argv[1]); print("" if v is None else v)' "$1"; }
A=/api/v1/repos/o/r
case "$m $p" in
    "GET $A/releases/tags/"*|"GET $A/tags/"*)
        # after_publish: the publish is answered, the tag points elsewhere
        t=${p##*/tags/}; sha=""
        if [ "$CI_FAKE_MODE" = after_publish ]; then [ -f "$F/patched" ] && sha=$(printf '%040d' 0)
        elif [ "$(cat "$F/draft" 2>/dev/null)" = False ] && [ "$t" = "$(cat "$F/tag" 2>/dev/null)" ]; then
            sha=$(git --git-dir="$CI_FAKE_BARE" rev-parse -q --verify "$(cat "$F/target" 2>/dev/null)^{commit}")
        fi
        [ -n "$sha" ] || err 404
        if [ -n "$w" ]; then printf 200; exit 0; fi
        printf '{"commit": {"sha": "%s"}}\n' "$sha" ;;
    "POST $A/releases")
        [ "$ct" = application/json ] || err 422
        [ "$CI_FAKE_MODE" = post_lost_none ] && exit 52
        printf '%s\n' "$d" > "$F/post.json"
        jf tag_name > "$F/tag"; jf target_commitish > "$F/target"
        if [ "$(jf draft)" = True ]; then echo True > "$F/draft"; else echo False > "$F/draft"; fi
        case "$CI_FAKE_MODE" in post_lost*) exit 52 ;; esac
        echo '{"id": 7}' ;;
    "GET $A/releases?draft=false&"*)
        # the published releases (vc_* scenarios). With CI_FAKE_PUBVC: page 1 a
        # published release naming versionCode 4, a draft naming a higher one and
        # a published release without the line; page 2 a published release naming
        # CI_FAKE_PUBVC, its body with CRLF line ends; page 3 empty
        [ "$CI_FAKE_MODE" = pub_fail ] && err 500
        [ -n "${CI_FAKE_PUBVC:-}" ] || { echo '[]'; exit 0; }
        case "$p" in
            *"&page=1") printf '%s\n' '[{"id": 20, "draft": false, "body": "Built by module-release #1.\nversionCode 4\nsha256 0"}, {"id": 21, "draft": true, "body": "versionCode 999"}, {"id": 22, "draft": false, "body": "no number here"}]' ;;
            *"&page=2") printf '[{"id": 23, "draft": false, "body": "Built by module-release #2.\\r\\nversionCode %s\\r\\nsha256 0"}]\n' "$CI_FAKE_PUBVC" ;;
            *) echo '[]' ;;
        esac ;;
    "GET $A/releases?"*)
        # the draft list (drafts=true&q=TAG): Forgejo matches q as a substring;
        # the release itself, a draft whose tag only contains it, a release
        # that is no draft
        [ "$CI_FAKE_MODE" = post_lost_nolist ] && err 500
        q=${p#*q=}; q=${q%%&*}
        printf '[{"id": 8, "tag_name": "%s0", "draft": true}, {"id": 11, "tag_name": "%s", "draft": false}' "$q" "$q"
        [ "$(cat "$F/draft" 2>/dev/null)" = True ] && printf ', {"id": 7, "tag_name": "%s", "draft": true}' "$q"
        [ "$CI_FAKE_MODE" = post_lost_two ] && printf ', {"id": 12, "tag_name": "%s", "draft": true}' "$q"
        echo ']' ;;
    "POST $A/releases/7/assets?name="*)
        [ "$CI_FAKE_MODE" = upload_fail ] && err 500
        printf '%s\n' "${p#*assets?name=}" > "$F/asset_name"
        cp "${fa#attachment=@}" "$F/asset"; echo '{"id": 9}' ;;
    "GET $A/releases/7/assets/9") echo '{"browser_download_url": "https://forge.example.invalid/attachments/9"}' ;;
    "GET /attachments/9") [ -f "$F/asset" ] || err 404; out < "$F/asset" ;;
    "GET /o/r/releases/download/"*)
        # the public link: the published release's tag, the asset's name
        r=${p#/o/r/releases/download/}
        [ "$(cat "$F/draft" 2>/dev/null)" = False ] && [ "${r%%/*}" = "$(cat "$F/tag" 2>/dev/null)" ] &&
            [ "${r#*/}" = "$(cat "$F/asset_name" 2>/dev/null)" ] && [ -f "$F/asset" ] || err 404
        out < "$F/asset" ;;
    "PATCH $A/releases/7")
        [ "$ct" = application/json ] || err 422
        [ "$CI_FAKE_MODE" = patch_refused ] && err 409
        printf '%s\n' "$d" > "$F/patch.json"; : > "$F/patched"
        if [ "$CI_FAKE_MODE" != after_publish ]; then
            v=$(jf target_commitish); [ -z "$v" ] || echo "$v" > "$F/target"
            v=$(jf draft); [ -z "$v" ] || echo "$v" > "$F/draft"
        fi
        [ "$CI_FAKE_MODE" = patch_lost ] && exit 52
        echo '{}' ;;
    "GET $A/releases/7")
        if [ "$(cat "$F/draft")" = True ]; then echo '{"draft": true}'; else echo '{"draft": false}'; fi ;;
    "DELETE $A/releases/7") rm -f "$F/draft" ;;
    # the list's other entries exist too: deleting one of them shows
    "GET $A/releases/8"|"GET $A/releases/12") echo '{"draft": true}' ;;
    "GET $A/releases/11") echo '{"draft": false}' ;;
    "DELETE $A/releases/8"|"DELETE $A/releases/11"|"DELETE $A/releases/12") : ;;
    "GET /o/r/raw/branch/main/update.json") git --git-dir="$CI_FAKE_BARE" show main:update.json | out ;;
    *) err 404 ;;
esac
EOF
chmod 755 "$D/bin/curl"
# git: the real one. A clone, fetch or push to the forge (its URL or origin)
# must carry the token as http.extraHeader from the environment
# (GIT_CONFIG_KEY_n / GIT_CONFIG_VALUE_n), else it is refused; noted in
# $CI_FAKE/auth. A token in git's arguments is noted as TOKEN-IN-ARGV, a
# RELEASE_TOKEN in its environment as a line in $CI_FAKE/env
cat > "$D/bin/git" <<EOF
#!/bin/sh
[ -n "\${CI_FAKE:-}" ] || exec "$(command -v git)" "\$@"
for a in "\$@"; do case "\$a" in *tok-example*) echo "git TOKEN-IN-ARGV" >> "\$CI_FAKE/calls" ;; esac; done
[ -n "\${RELEASE_TOKEN+x}" ] && echo "git RELEASE_TOKEN" >> "\$CI_FAKE/env"
net=""; for a in "\$@"; do case "\$a" in clone|fetch|push) net=\$a; break ;; esac; done
case " \$* " in *" origin "*|*" $FORGE/"*) ;; *) net="" ;; esac
if [ -n "\$net" ]; then
    i=0; ok=no
    while [ "\$i" -lt "\${GIT_CONFIG_COUNT:-0}" ]; do
        eval "k=\\\${GIT_CONFIG_KEY_\$i-} v=\\\${GIT_CONFIG_VALUE_\$i-}"
        [ "\$(printf '%s' "\$k" | tr A-Z a-z)" = http.extraheader ] && [ "\$v" = "Authorization: token tok-example" ] && ok=yes
        i=\$((i + 1))
    done
    echo "git \$net auth=\$ok" >> "\$CI_FAKE/auth"
    [ "\$ok" = yes ] || { echo "fatal: Authentication failed (example)" >&2; exit 128; }
fi
exec "$(command -v git)" "\$@"
EOF
chmod 755 "$D/bin/git"

for mode in upload_fail patch_lost patch_refused ok post_lost post_lost_two post_lost_nolist post_lost_none after_publish out_link; do
    R="$D/$mode"; O="$R/work/.ci-out"; mkdir -p "$R/work" "$R/fake"
    if [ "$mode" = out_link ]; then mkdir -p "$R/elsewhere"; ln -s ../elsewhere "$O"; else mkdir -p "$O"; fi
    # what the build step leaves: the built commit (no upstream merge), no
    # upstream note, the module zip
    printf '%s\n\n' "$BASE" > "$O/src"
    : > "$O/desc"
    git --git-dir="$BARE" show main:module.prop > "$R/module.prop"
    python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    z.write(sys.argv[2], "module.prop"); z.writestr("service.sh", "#!/system/bin/sh\n")' "$O/module.zip" "$R/module.prop"
    head0=$(git --git-dir="$BARE" rev-parse main)
    ( cd "$R" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$D/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        CI_FAKE="$R/fake" CI_FAKE_MODE="$mode" CI_FAKE_BARE="$BARE" \
        RELEASE_TOKEN="$(printf 'tok-%s' example)" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$BASE" RUN_NUMBER=3 \
        bash "$S" release "$R/work" > "$R/log" 2>&1 )
    rc=$?
    del=$(grep -c '^DELETE ' "$R/fake/calls" 2>/dev/null)
    tok=$(grep -c TOKEN-IN-ARGV "$R/fake/calls" 2>/dev/null)
    case "$mode" in
        ok)
            head1=$(git --git-dir="$BARE" rev-parse main)
            uj=$(git --git-dir="$BARE" show main:update.json | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d["version"], d["versionCode"], d["zipUrl"])')
            mp=$(git --git-dir="$BARE" show main:module.prop | grep -E '^(version|versionCode|updateJson)=' | tr '\n' ' ')
            echo "ok: rc=$rc delete=$del token_in_argv=$tok draft=$(cat "$R/fake/draft" 2>/dev/null) main_moved=$([ "$head0" != "$head1" ] && echo yes || echo no)"
            echo "ok_update_json: $uj"
            echo "ok_module_prop: ${mp% }"
            echo "ok_env: token_in_env=$(cat "$R/fake/env" 2>/dev/null | grep -c .)"
            echo "ok_auth: api_noauth=$(grep -c '^[A-Z]* /api/.* auth=no$' "$R/fake/auth") anon_auth=$(grep -c '^GET /o/r/releases/download/.* auth=yes$' "$R/fake/auth") git=$(grep -c '^git [a-z]* auth=yes$' "$R/fake/auth") git_noauth=$(grep -c '^git [a-z]* auth=no$' "$R/fake/auth")" ;;
        after_publish) echo "$mode: rc=$rc delete=$del draft_gets=$(grep -c '^GET /api/v1/repos/o/r/releases/7$' "$R/fake/calls") token_in_argv=$tok" ;;
        out_link) echo "$mode: rc=$rc calls=$(cat "$R/fake/calls" 2>/dev/null | grep -c .)" ;;
        post_lost*) echo "$mode: rc=$rc deleted=$(sed -n 's#^DELETE /api/v1/repos/o/r##p' "$R/fake/calls" | tr '\n' ' ')posts=$(grep -c '^POST /api/v1/repos/o/r/releases$' "$R/fake/calls") token_in_argv=$tok" ;;
        *) echo "$mode: rc=$rc delete=$del token_in_argv=$tok main_moved=$([ "$head0" != "$(git --git-dir="$BARE" rev-parse main)" ] && echo yes || echo no)" ;;
    esac
done

# up_version: a repo of its own on the fake forge (o/r is mapped to it by its
# own gitconfig), an upstream in a local folder. Main's module.prop holds the
# last release's lines (1.0-ci2, versionCode 5); upstream moved on to 1.1
# (versionCode 3) and main merged it keeping its own lines, as a hand merge
# of the conflict does. The build note's upstream sha (src, the build user's
# file) names the older upstream commit: it is not what the name comes from.
U="$D/up_version"; mkdir -p "$U/work/.ci-out" "$U/fake"
gu() { git -C "$1" -c user.name=Test -c user.email=test@example.invalid "${@:2}"; }
git init -q -b main "$U/up"
printf '%s\n' id=demo name=Demo version=1.0 versionCode=3 > "$U/up/module.prop"
gu "$U/up" add -A; gu "$U/up" commit -q -m 'upstream 1.0'
UP1=$(git -C "$U/up" rev-parse HEAD)
git clone -q "$U/up" "$U/fork"
mkdir -p "$U/fork/.forgejo"
printf '%s\n' ZIP_PREFIX=demo VERSION_CODE_FLOOR=1 UPDATE_JSON_PATH=update.json SYNC_ROOT_PROP=module.prop \
    "UPSTREAM_URL=$U/up" UPSTREAM_BRANCH=main 'build() { :; }' > "$U/fork/.forgejo/module-ci.conf"
printf '%s\n' id=demo name=Demo version=1.0-ci2 versionCode=5 "updateJson=$FORGE/o/r/raw/branch/main/update.json" > "$U/fork/module.prop"
printf '{}\n' > "$U/fork/update.json"
gu "$U/fork" add -A; gu "$U/fork" commit -q -m 'fork, release 1.0-ci2'
printf '%s\n' id=demo name=Demo version=1.1 versionCode=3 > "$U/up/module.prop"
gu "$U/up" commit -q -am 'upstream 1.1'
gu "$U/fork" fetch -q "$U/up" main
gu "$U/fork" merge -q --no-edit -s ours FETCH_HEAD
git init -q --bare -b main "$U/forge.git"
git -C "$U/fork" push -q "$U/forge.git" main
UB=$(git -C "$U/fork" rev-parse HEAD)
printf '[url "%s"]\n\tinsteadOf = %s/o/r.git\n' "$U/forge.git" "$FORGE" > "$U/gitconfig"
printf '%s\n%s\n' "$UB" "$UP1" > "$U/work/.ci-out/src"
: > "$U/work/.ci-out/desc"
python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    z.write(sys.argv[2], "module.prop")' "$U/work/.ci-out/module.zip" "$U/fork/module.prop"
( cd "$U" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$U/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
    CI_FAKE="$U/fake" CI_FAKE_MODE=ok CI_FAKE_BARE="$U/forge.git" \
    RELEASE_TOKEN="$(printf 'tok-%s' example)" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$UB" RUN_NUMBER=3 \
    bash "$S" release "$U/work" > "$U/log" 2>&1 )
rc=$?
uj=$(git --git-dir="$U/forge.git" show main:update.json | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d.get("version"), d.get("versionCode"))')
echo "up_version: rc=$rc update_json=$uj $(git --git-dir="$U/forge.git" show main:module.prop | grep -E '^(version|versionCode)=' | tr '\n' ' ' | sed 's/ $//')"
# up_version_merge: the same main, upstream gained a commit that leaves
# module.prop alone; the build step merged it (merge commit, merge.bundle and
# src made as module-ci.sh build makes them): the release takes the version at
# that upstream commit too, and pushes the merge
M="$D/up_version_merge"; mkdir -p "$M/work/.ci-out" "$M/fake"
printf 'b\n' > "$U/up/b"; gu "$U/up" add b; gu "$U/up" commit -q -m 'upstream: b'
UP3=$(git -C "$U/up" rev-parse HEAD)
git init -q --bare -b main "$M/forge.git"
git -C "$U/fork" push -q "$M/forge.git" main
git clone -q "$M/forge.git" "$M/b"
gu "$M/b" fetch -q "$U/up" main
gu "$M/b" merge -q --no-ff --no-edit -m "Merge up main ${UP3:0:12}" FETCH_HEAD
MS=$(git -C "$M/b" rev-parse HEAD)
git -C "$M/b" bundle create -q "$M/work/.ci-out/merge.bundle" "$UB..main"
printf '%s\n%s\n' "$MS" "$UP3" > "$M/work/.ci-out/src"
: > "$M/work/.ci-out/desc"
python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    z.write(sys.argv[2], "module.prop")' "$M/work/.ci-out/module.zip" "$M/b/module.prop"
printf '[url "%s"]\n\tinsteadOf = %s/o/r.git\n' "$M/forge.git" "$FORGE" > "$M/gitconfig"
( cd "$M" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$M/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
    CI_FAKE="$M/fake" CI_FAKE_MODE=ok CI_FAKE_BARE="$M/forge.git" \
    RELEASE_TOKEN="$(printf 'tok-%s' example)" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$UB" RUN_NUMBER=3 \
    bash "$S" release "$M/work" > "$M/log" 2>&1 )
rc=$?
uj=$(git --git-dir="$M/forge.git" show main:update.json | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d.get("version"), d.get("versionCode"))')
echo "up_version_merge: rc=$rc update_json=$uj merge_on_main=$(git --git-dir="$M/forge.git" merge-base --is-ancestor "$MS" main 2>/dev/null && echo yes || echo no)"

# the build step as root, after a build user that planted links: setpriv
# runs only the build user's bash (as this user), and only with the options
# that drop root (--reuid=1000 --regid=1000 --clear-groups), never `kill -9 -1`;
# every call is recorded in $D/setpriv.log (the build user's call comes with
# the environment module-ci.sh cleared) and in SETPRIV_LOG. chown does nothing. Each scenario has its own repo, with SCRIPT as its module-ci.sh
printf '#!/bin/sh\nALL_LOG=%s\n' "'$D/setpriv.log'" > "$D/bin/setpriv"
cat >> "$D/bin/setpriv" <<'EOF'
echo "$*" >> "$ALL_LOG"
[ -z "${SETPRIV_LOG:-}" ] || echo "$*" >> "$SETPRIV_LOG"
case " $* " in
    " --reuid=1000 --regid=1000 --clear-groups bash "*) shift 3; exec "$@" ;;
    *" bash "*) echo "setpriv: refused (example)" >&2; exit 1 ;;
esac
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$D/bin/chown"
chmod 755 "$D/bin/setpriv" "$D/bin/chown"
for mode in links_desc links_out links_merge links_merge_in build_fail; do
    B="$D/$mode"; mkdir -p "$B/repo/.forgejo" "$B/other"
    printf 'secret-example\n' > "$B/secret"; printf 'victim-example\n' > "$B/victim"
    cp "$S" "$B/repo/.forgejo/module-ci.sh"
    case "$mode" in links_merge*) printf 'UPSTREAM_URL=%s\nUPSTREAM_BRANCH=main\n' "$B/up" > "$B/repo/.forgejo/module-ci.conf" ;; esac
    cat >> "$B/repo/.forgejo/module-ci.conf" <<'EOF'
build() {
    case "$WORK" in
        */links_desc/repo) printf x > "$OUT/module.zip"; ln -s ../../secret "$OUT/upstream-desc"; ln -s ../../victim "$OUT/desc" ;;
        */links_out/repo) rm -rf "$OUT"; ln -s ../other "$OUT"; printf x > "$OUT/module.zip" ;;
        */build_fail/repo) echo "example build failure" >&2; return 1 ;;
        *) printf x > "$OUT/module.zip" ;;
    esac
}
EOF
    printf 'id=demo\n' > "$B/repo/module.prop"
    git -C "$B/repo" init -q -b main
    git -C "$B/repo" add -A
    git -C "$B/repo" -c user.name=Test -c user.email=test@example.invalid commit -q -m seed
    if [ "$mode" = links_merge ]; then
        git clone -q "$B/repo" "$B/up"
        ln -s ../other "$B/up/.ci-out"
        git -C "$B/up" add .ci-out
        git -C "$B/up" -c user.name=Test -c user.email=test@example.invalid commit -q -m 'upstream: .ci-out as a link'
    elif [ "$mode" = links_merge_in ]; then
        git clone -q "$B/repo" "$B/up"
        mkdir "$B/up/.ci-out"
        ln -s ../../victim "$B/up/.ci-out/src"
        ln -s ../../secret "$B/up/.ci-out/merge.bundle"
        git -C "$B/up" add .ci-out
        git -C "$B/up" -c user.name=Test -c user.email=test@example.invalid commit -q -m 'upstream: links in .ci-out'
    fi
    : > "$B/setpriv.log"
    ( cd "$B" && env PATH="$D/bin:$PATH" SETPRIV_LOG="$B/setpriv.log" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$D/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$(git -C "$B/repo" rev-parse HEAD)" \
        bash "$S" build "$B/repo" > "$B/log" 2>&1 )
    rc=$?
    d="$B/repo/.ci-out/desc"
    if [ -L "$d" ]; then k="link"; elif [ -f "$d" ]; then k="file"; else k="none"; fi
    echo "$mode setpriv: builds=$(grep -cxF -e "--reuid=1000 --regid=1000 --clear-groups bash $B/repo/.forgejo/module-ci.sh build-user $B/repo" "$D/setpriv.log") kills=$(grep -cx -e '--reuid=1000 --regid=1000 --clear-groups kill -9 -1' "$B/setpriv.log")"
    echo "$mode: rc=$rc secret=$(head -n1 "$B/secret" | tr -cd '[:print:]') victim=$(head -n1 "$B/victim" | tr -cd '[:print:]') desc=$k desc_secret=$(cat "$d" 2>/dev/null | grep -c secret-example) other=$(find "$B/other" -mindepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
done

# resolve_*: the build step merges an upstream that bumped its version. A
# conflict only in what the release commit writes (update.json, the version=
# and versionCode= lines of module.prop) keeps main's side, upstream's other
# changes stay; the release check repeats that resolution. Any other conflict
# stops the build. Each scenario: up/ (upstream), repo/ (the fork, SCRIPT as
# its module-ci.sh), forge.git (main = the fork before the merge).
rs_repos() {  # rs_repos DIR KIND (ok | other | prop)
    git init -q -b main "$1/up"
    printf '%s\n' id=demo name=Demo version=1.0 versionCode=3 'description=Demo module' updateJson=https://up.example.invalid/update.json > "$1/up/module.prop"
    printf '{"version": "1.0"}\n' > "$1/up/update.json"; printf 'a\n' > "$1/up/a"
    gu "$1/up" add -A; gu "$1/up" commit -q -m 'upstream 1.0'
    git clone -q "$1/up" "$1/repo"
    mkdir -p "$1/repo/.forgejo"; cp "$S" "$1/repo/.forgejo/module-ci.sh"
    printf '%s\n' "UPSTREAM_URL=$1/up" UPSTREAM_BRANCH=main ZIP_PREFIX=demo VERSION_CODE_FLOOR=1 VERSION_CODE_OFFSET=1 UPDATE_JSON_PATH=update.json \
        SYNC_ROOT_PROP=module.prop 'build() { pack_paths module.prop a; }' > "$1/repo/.forgejo/module-ci.conf"
    sed -i "s|^version=.*|version=1.0-ci2|; s|^versionCode=.*|versionCode=5|; s|^updateJson=.*|updateJson=$FORGE/o/r/raw/branch/main/update.json|" "$1/repo/module.prop"
    printf '{"version": "1.0-ci2", "versionCode": 5}\n' > "$1/repo/update.json"
    case "$2" in other) printf 'a fork\n' > "$1/repo/a" ;; prop) sed -i 's/^description=.*/description=Fork text/' "$1/repo/module.prop" ;; esac
    gu "$1/repo" add -A; gu "$1/repo" commit -q -m 'fork, release 1.0-ci2'
    sed -i 's/^name=.*/name=Demo Two/; s/^version=.*/version=1.1/; s/^versionCode=.*/versionCode=4/' "$1/up/module.prop"
    printf '{"version": "1.1"}\n' > "$1/up/update.json"; printf 'b\n' > "$1/up/b"
    case "$2" in other) printf 'a upstream\n' > "$1/up/a" ;; prop) sed -i 's/^description=.*/description=Upstream text/' "$1/up/module.prop" ;; esac
    gu "$1/up" add -A; gu "$1/up" commit -q -m 'upstream 1.1'
    RS_BASE=$(git -C "$1/repo" rev-parse HEAD)
    git init -q --bare -b main "$1/forge.git"
    git -C "$1/repo" push -q "$1/forge.git" main
    printf '[url "%s"]\n\tinsteadOf = %s/o/r.git\n' "$1/forge.git" "$FORGE" > "$1/gitconfig"
}
rs_build() {  # rs_build DIR - the build step, as root (stubs as above)
    ( cd "$1" && env PATH="$D/bin:$PATH" SETPRIV_LOG="$1/setpriv.log" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$1/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$RS_BASE" bash "$S" build "$1/repo" > "$1/build.log" 2>&1 )
}
rs_release() {  # rs_release DIR - the release step on the build's results
    ( cd "$1" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$1/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        CI_FAKE="$1/fake" CI_FAKE_MODE=ok CI_FAKE_BARE="$1/forge.git" \
        RELEASE_TOKEN="$(printf 'tok-%s' example)" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$RS_BASE" RUN_NUMBER=3 \
        bash "$S" release "$1/repo" > "$1/release.log" 2>&1 )
}
rs_prop() { git -C "$1/repo" show "HEAD:module.prop" 2>/dev/null | grep -E "^($2)=" | tr '\n' ' ' | sed 's/ $//'; }
for mode in resolve_ok resolve_other resolve_prop resolve_tamper; do
    R="$D/$mode"; mkdir -p "$R/fake"
    case "$mode" in resolve_other) rs_repos "$R" other ;; resolve_prop) rs_repos "$R" prop ;; *) rs_repos "$R" ok ;; esac
    rs_build "$R"; brc=$?
    case "$mode" in
        resolve_ok)
            m=$(git -C "$R/repo" rev-parse HEAD)
            rs_release "$R"; rrc=$?
            uj=$(git --git-dir="$R/forge.git" show main:update.json | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d.get("version"), d.get("versionCode"))')
            echo "$mode: build_rc=$brc $(rs_prop "$R" 'name|version|versionCode|description') fork_feed=$(rs_prop "$R" updateJson | grep -c "$FORGE") update_json_main=$(git -C "$R/repo" show HEAD:update.json 2>/dev/null | grep -c '1.0-ci2') b=$(git -C "$R/repo" cat-file -e HEAD:b 2>/dev/null && echo yes || echo no) release_rc=$rrc released=$uj merge_on_main=$(git --git-dir="$R/forge.git" merge-base --is-ancestor "$m" main 2>/dev/null && echo yes || echo no)" ;;
        resolve_tamper)
            # the merge on main carries upstream's version lines instead of main's:
            # same parents, another tree; bundle and src made for it
            if [ "$brc" = 0 ]; then
                ti="$R/tamper.idx"; mt=$(git -C "$R/repo" rev-parse "HEAD^{tree}")
                GIT_INDEX_FILE="$ti" git -C "$R/repo" read-tree "$mt"
                bl=$(git -C "$R/up" show HEAD:module.prop | git -C "$R/repo" hash-object -w --stdin)
                GIT_INDEX_FILE="$ti" git -C "$R/repo" update-index --cacheinfo "100644,$bl,module.prop"
                tt=$(GIT_INDEX_FILE="$ti" git -C "$R/repo" write-tree)
                tm=$(gu "$R/repo" commit-tree "$tt" -p "$RS_BASE" -p "$(git -C "$R/up" rev-parse HEAD)" -m "Merge up main")
                git -C "$R/repo" update-ref refs/heads/main "$tm"
                rm -f "$R/repo/.ci-out/merge.bundle"; git -C "$R/repo" bundle create -q "$R/repo/.ci-out/merge.bundle" "$RS_BASE..main"
                printf '%s\n%s\n' "$tm" "$(git -C "$R/up" rev-parse HEAD)" > "$R/repo/.ci-out/src"
            fi
            rs_release "$R"; rrc=$?
            echo "$mode: build_rc=$brc release_rc=$rrc calls=$(cat "$R/fake/calls" 2>/dev/null | grep -c .) refused=$(grep -c 'merge tree differs' "$R/release.log")" ;;
        *) echo "$mode: build_rc=$brc stopped=$(grep -c 'merge conflict with upstream' "$R/build.log") main_at_base=$([ "$(git -C "$R/repo" rev-parse HEAD)" = "$RS_BASE" ] && echo yes || echo no) zip=$([ -f "$R/repo/.ci-out/module.zip" ] && echo yes || echo no)" ;;
    esac
done

# resolve_crisscross: main and upstream merged each other (criss-cross), so
# they have two best merge bases; then upstream bumped its version and set
# its description back, main made another release. git merges against the
# merge of both bases; one base alone gives another module.prop depending on
# which one git names: the build stops instead of picking one
R="$D/resolve_crisscross"; mkdir -p "$R"
git init -q -b main "$R/up"
printf '%s\n' id=demo name=Demo version=1.0 versionCode=3 'description=Upstream text' > "$R/up/module.prop"
printf '{"version": "1.0"}\n' > "$R/up/update.json"
gu "$R/up" add -A; gu "$R/up" commit -q -m 'upstream 1.0'
git clone -q "$R/up" "$R/repo"
mkdir -p "$R/repo/.forgejo"; cp "$S" "$R/repo/.forgejo/module-ci.sh"
printf '%s\n' "UPSTREAM_URL=$R/up" UPSTREAM_BRANCH=main ZIP_PREFIX=demo VERSION_CODE_FLOOR=1 UPDATE_JSON_PATH=update.json \
    SYNC_ROOT_PROP=module.prop 'build() { pack_paths module.prop; }' > "$R/repo/.forgejo/module-ci.conf"
sed -i 's/^version=.*/version=1.0-ci2/; s/^versionCode=.*/versionCode=5/' "$R/repo/module.prop"
gu "$R/repo" add -A; gu "$R/repo" commit -q -m 'fork, release 1.0-ci2'
sed -i 's/^description=.*/description=Fork text/' "$R/repo/module.prop"; gu "$R/repo" commit -q -am 'fork: description'
printf 'u\n' > "$R/up/u"; gu "$R/up" add u; gu "$R/up" commit -q -m 'upstream: u'
B_UP=$(git -C "$R/up" rev-parse HEAD); B_FK=$(git -C "$R/repo" rev-parse HEAD)
gu "$R/repo" fetch -q "$R/up" main; gu "$R/repo" merge -q --no-ff --no-edit "$B_UP"
gu "$R/up" fetch -q "$R/repo" "$B_FK"; gu "$R/up" merge -q --no-ff --no-edit "$B_FK"
sed -i 's/^name=.*/name=Demo Two/; s/^version=.*/version=1.1/; s/^versionCode=.*/versionCode=4/; s/^description=.*/description=Upstream text/' "$R/up/module.prop"
gu "$R/up" commit -q -am 'upstream 1.1, description back'
sed -i 's/^version=.*/version=1.0-ci3/; s/^versionCode=.*/versionCode=6/' "$R/repo/module.prop"
gu "$R/repo" commit -q -am 'fork, release 1.0-ci3'
RS_BASE=$(git -C "$R/repo" rev-parse HEAD)
git init -q --bare -b main "$R/forge.git"; git -C "$R/repo" push -q "$R/forge.git" main
printf '[url "%s"]\n\tinsteadOf = %s/o/r.git\n' "$R/forge.git" "$FORGE" > "$R/gitconfig"
rs_build "$R"; brc=$?
echo "resolve_crisscross: build_rc=$brc bases=$(git -C "$R/repo" merge-base --all "$RS_BASE" "$(git -C "$R/up" rev-parse HEAD)" | grep -c .) stopped=$(grep -c 'merge conflict with upstream' "$R/build.log") named=$(grep -c 'several merge bases' "$R/build.log") main_at_base=$([ "$(git -C "$R/repo" rev-parse HEAD)" = "$RS_BASE" ] && echo yes || echo no) zip=$([ -f "$R/repo/.ci-out/module.zip" ] && echo yes || echo no)"

# old_git: resolve_ok's repos, built with a git that has no `merge-tree
# --write-tree` (before 2.38; a fake git in a folder of its own, first on
# PATH for this build only): the build stops and the log names the cause
R="$D/old_git"; mkdir -p "$R/oldgit"; rs_repos "$R" ok
printf '#!/bin/sh\ncase " $* " in *" merge-tree "*"--write-tree "*) echo "usage: git merge-tree <base-tree> <branch1> <branch2>" >&2; exit 129 ;; esac\nexec "%s" "$@"\n' "$(command -v git)" > "$R/oldgit/git"
chmod 755 "$R/oldgit/git"
( cd "$R" && env PATH="$R/oldgit:$D/bin:$PATH" SETPRIV_LOG="$R/setpriv.log" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$R/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
    SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$RS_BASE" bash "$S" build "$R/repo" > "$R/build.log" 2>&1 )
brc=$?
echo "old_git: build_rc=$brc named=$(grep -c 'needs git 2.38' "$R/build.log") main_at_base=$([ "$(git -C "$R/repo" rev-parse HEAD)" = "$RS_BASE" ] && echo yes || echo no) zip=$([ -f "$R/repo/.ci-out/module.zip" ] && echo yes || echo no)"

# push_reject / json_reject: resolve_ok's build (a merge to push), the forge
# refuses a push (pre-receive hook of the local bare repo). push_reject: the
# merge push before the publish - the draft is deleted, nothing published,
# main unmoved. json_reject: only the update.json commit after the publish -
# the release stays, the job fails
for mode in push_reject json_reject; do
    R="$D/$mode"; mkdir -p "$R/fake"; rs_repos "$R" ok; rs_build "$R"; brc=$?
    if [ "$mode" = push_reject ]; then printf '#!/bin/sh\necho "rejected (example)" >&2\nexit 1\n' > "$R/forge.git/hooks/pre-receive"
    else
        cat > "$R/forge.git/hooks/pre-receive" <<'EOF'
#!/bin/sh
while read -r old new ref; do
    case "$(git log -1 --format=%s "$new")" in "update.json:"*) echo "rejected (example)" >&2; exit 1 ;; esac
done
exit 0
EOF
    fi
    chmod 755 "$R/forge.git/hooks/pre-receive"
    m=$(git -C "$R/repo" rev-parse HEAD)
    rs_release "$R"; rrc=$?
    echo "$mode: build_rc=$brc release_rc=$rrc deleted=$(sed -n 's#^DELETE /api/v1/repos/o/r##p' "$R/fake/calls" | tr '\n' ' ')patches=$(grep -c '^PATCH ' "$R/fake/calls") merge_on_main=$(git --git-dir="$R/forge.git" merge-base --is-ancestor "$m" main 2>/dev/null && echo yes || echo no) update_json_main=$(git --git-dir="$R/forge.git" show main:update.json | grep -c '1.0-ci2')"
done
# build_env: the build user's environment holds only the listed variables:
# a forge token or any other variable of the caller never reaches build()
B="$D/build_env"; mkdir -p "$B/repo/.forgejo"
cp "$S" "$B/repo/.forgejo/module-ci.sh"
printf '%s\n' 'build() { env > "$OUT/env.txt"; printf x > "$OUT/module.zip"; }' > "$B/repo/.forgejo/module-ci.conf"
printf 'id=demo\n' > "$B/repo/module.prop"
git -C "$B/repo" init -q -b main; git -C "$B/repo" add -A; gu "$B/repo" commit -q -m seed
( cd "$B" && env PATH="$D/bin:$PATH" SETPRIV_LOG="$B/setpriv.log" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$D/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
    RELEASE_TOKEN="$(printf 'tok-%s' example)" CI_OTHER_EXAMPLE=other-example SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$(git -C "$B/repo" rev-parse HEAD)" \
    bash "$S" build "$B/repo" > "$B/log" 2>&1 )
rc=$?
e="$B/repo/.ci-out/env.txt"
echo "build_env: rc=$rc token=$(grep -c tok-example "$e") other=$(grep -c other-example "$e") server_url=$(grep -c "^SERVER_URL=$FORGE\$" "$e") home=$(grep -c '^HOME=.*/\.ci-home$' "$e")"

# up_moved / up_moved_base: upstream moves between the build step's fetch and the
# release step's (it merges a commit of main, as a merged pull request does)
R="$D/up_moved"; mkdir -p "$R/fake"
export GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" GIT_AUTHOR_DATE="2026-01-01T00:00:00Z"
rs_repos "$R" ok
unset GIT_COMMITTER_DATE GIT_AUTHOR_DATE
gu "$R/repo" commit -q --allow-empty -m 'fork: a later commit'; RS_BASE=$(git -C "$R/repo" rev-parse HEAD); git -C "$R/repo" push -q "$R/forge.git" main
rs_build "$R"; brc=$?
gu "$R/up" fetch -q "$R/repo" "$RS_BASE"; gu "$R/up" merge -q --no-ff --no-edit -s ours FETCH_HEAD
rs_release "$R"; rrc=$?
git -C "$R/repo" fetch -q "$R/up" main
echo "up_moved: build_rc=$brc bases=$(git -C "$R/repo" merge-base --all FETCH_HEAD "$(sed -n 1p "$R/repo/.ci-out/src")" | grep -c .) release_rc=$rrc released=$(git --git-dir="$R/forge.git" show main:update.json | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d.get("version"), d.get("versionCode"))')"
R="$D/up_moved_base"; mkdir -p "$R/fake"; rs_repos "$R" ok
F1=$RS_BASE
gu "$R/repo" fetch -q "$R/up" main; gu "$R/repo" merge -q --no-ff --no-edit -s ours FETCH_HEAD
RS_BASE=$(git -C "$R/repo" rev-parse HEAD); git -C "$R/repo" push -q "$R/forge.git" main
rs_build "$R"; brc=$?
gu "$R/up" fetch -q "$R/repo" "$F1"; gu "$R/up" merge -q --no-ff --no-edit -s ours FETCH_HEAD
rs_release "$R"; rrc=$?
git -C "$R/repo" fetch -q "$R/up" main
echo "up_moved_base: build_rc=$brc merged=$([ "$(sed -n 1p "$R/repo/.ci-out/src")" = "$RS_BASE" ] && echo no || echo yes) bases=$(git -C "$R/repo" merge-base --all FETCH_HEAD "$RS_BASE" | grep -c .) release_rc=$rrc calls=$(cat "$R/fake/calls" 2>/dev/null | grep -c .) refused=$(grep -c 'several merge bases' "$R/release.log")"

# vc_*: the release's versionCode against what was released before. Main's
# module.prop says versionCode=5 (vc_lowered: 3, lowered by a merge or by
# hand), VERSION_CODE_OFFSET=1. Main's update.json and the published releases
# (fake list) as each scenario says. Prints the run's exit code, the release
# POSTs and the versionCode in main's update.json afterwards.
#   vc_ok         update.json 5, nothing published above: 6, as always
#   vc_lowered    module.prop 3, update.json 5: 6, not 4
#   vc_published  update.json 5, a published release names 6 (its update.json
#                 commit was refused): 7, not 6 again; a draft naming 999 and a
#                 body without the line do not count
#   vc_nojson     no update.json on main: 6
#   vc_nokey      update.json {} (none written yet): 6
#   vc_badjson    update.json is not JSON: stopped, nothing posted
#   vc_badvc      update.json names "7" as a string: stopped, nothing posted
#   vc_listfail   the release list cannot be read: stopped, nothing posted
for mode in vc_ok vc_lowered vc_published vc_nojson vc_nokey vc_badjson vc_badvc vc_listfail; do
    R="$D/$mode"; mkdir -p "$R/seed/.forgejo" "$R/work/.ci-out" "$R/fake"
    printf '%s\n' ZIP_PREFIX=demo VERSION_CODE_FLOOR=1 VERSION_CODE_OFFSET=1 UPDATE_JSON_PATH=update.json SYNC_ROOT_PROP=module.prop 'build() { :; }' > "$R/seed/.forgejo/module-ci.conf"
    vc=5; [ "$mode" = vc_lowered ] && vc=3
    printf '%s\n' id=demo name=Demo version=1.0-ci4 "versionCode=$vc" "updateJson=$FORGE/o/r/raw/branch/main/update.json" > "$R/seed/module.prop"
    case "$mode" in
        vc_nojson) : ;;
        vc_nokey) printf '{}\n' > "$R/seed/update.json" ;;
        vc_badjson) printf 'version 1.0-ci4\n' > "$R/seed/update.json" ;;
        vc_badvc) printf '{"version": "1.0-ci4", "versionCode": "7"}\n' > "$R/seed/update.json" ;;
        *) printf '{"version": "1.0-ci4", "versionCode": 5}\n' > "$R/seed/update.json" ;;
    esac
    git -C "$R/seed" init -q -b main; git -C "$R/seed" add -A; gu "$R/seed" commit -q -m seed
    git init -q --bare -b main "$R/forge.git"; git -C "$R/seed" push -q "$R/forge.git" main
    VB=$(git -C "$R/seed" rev-parse HEAD)
    printf '[url "%s"]\n\tinsteadOf = %s/o/r.git\n' "$R/forge.git" "$FORGE" > "$R/gitconfig"
    printf '%s\n\n' "$VB" > "$R/work/.ci-out/src"; : > "$R/work/.ci-out/desc"
    python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    z.write(sys.argv[2], "module.prop")' "$R/work/.ci-out/module.zip" "$R/seed/module.prop"
    pv=""; [ "$mode" = vc_published ] && pv=6
    fm=ok; [ "$mode" = vc_listfail ] && fm=pub_fail
    ( cd "$R" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$R/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        CI_FAKE="$R/fake" CI_FAKE_MODE="$fm" CI_FAKE_BARE="$R/forge.git" CI_FAKE_PUBVC="$pv" \
        RELEASE_TOKEN="$(printf 'tok-%s' example)" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$VB" RUN_NUMBER=5 \
        bash "$S" release "$R/work" > "$R/log" 2>&1 )
    rc=$?
    uj=$(git --git-dir="$R/forge.git" show main:update.json 2>/dev/null | python3 -I -c 'import json, sys
try: print(json.load(sys.stdin).get("versionCode"))
except Exception: print("-")')
    echo "$mode: rc=$rc posts=$(cat "$R/fake/calls" 2>/dev/null | grep -c '^POST /api/v1/repos/o/r/releases$') update_json_vc=$uj zip_vc=$(unzip -p "$R/fake/asset" module.prop 2>/dev/null | sed -n 's/^versionCode=//p')"
done

if [ -n "$TREE" ]; then
    W="$D/build"; mkdir -p "$W"
    tar -C "$TREE" --exclude=./.git --exclude=./tests/.run -cf - . | tar -C "$W" -xf -
    rm -rf "$W/.ci-out"; mkdir -p "$W/.ci-out"
    ( cd "$W" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$BASE" \
        bash "$S" build-user "$W" > "$D/build.log" 2>&1 )
    rc=$?
    echo "build: rc=$rc top=$(unzip -Z1 "$W/.ci-out/module.zip" 2>/dev/null | cut -d/ -f1 | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//')"
fi
