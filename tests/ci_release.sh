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
#   src_planted   the build user left .ci-out/src naming another commit and a
#                 merge.bundle: neither is read, the dispatched commit is released
#   links_desc    the build step (mode build: setpriv and chown are stubs,
#                 the build user's bash runs as this user) after a build()
#                 that links upstream-desc to one file and desc to another:
#                 neither is read or written through the link
#   links_out     the same, the build() puts a link to another folder in
#                 place of .ci-out: refused, nothing written there
#   up_version    main has merged an upstream whose module.prop names a newer
#                 version than main's (whose version lines the release commit
#                 writes): the release is named after upstream's version, the
#                 versionCode is main's + VERSION_CODE_OFFSET as always
#   build_fail    the same, build() fails: the job fails, and the build user's
#                 processes are still killed (the stub records the kill)
#   up_new        upstream has a commit main does not hold: the build stops
#                 before build() runs, nothing merged, no zip
#   up_merged     main merged upstream by hand: the build passes, the release is
#                 named after upstream's version and published at the dispatched
#                 commit, main gains only the update.json commit
#   json_reject   the same, the forge refuses only the update.json commit after
#                 the publish: the release stays, the job fails (after a bounded
#                 number of pushes)
#   push_race     the same as up_merged, a foreign commit lands on main between
#                 the release's fetch and its first push of update.json: fetched
#                 again, the update.json commit made on the new tip, the foreign
#                 commit kept
#   push_lost     the same, the first push of update.json lands but its reply is
#                 lost: the retry finds the files on main, no second commit
#   build_env     the build step run with a token and another variable in
#                 its environment: build() sees neither, the listed ones it does
#   cmd_files     the build step in a runner (GITHUB_ACTIONS=true) with the runner's
#                 file-command files (GITHUB_ENV, GITHUB_PATH, ...: mode 0666 as
#                 forgejo-runner makes them): build() sees them owner-only; it
#                 appends a BASH_ENV line and a PATH entry (as their owner here,
#                 so the mode does not stop it): the step fails after the build
#   cmd_files_ok  the same, build() leaves them alone: the step passes
#   cmd_files_noenv  a runner step without GITHUB_ENV / GITHUB_PATH: stopped
#                 before build() runs
#   cmd_files_dir the files in a folder others can write (another file could be
#                 put in place): stopped before build() runs
#   up_moved_base main had merged upstream already (no merge built), upstream
#                 then merges an older commit of main: two merge bases, the
#                 release stops before any forge call
#   vc_*          the versionCode against the last released one (see there)
#   notes_*       the release body's changelog section (see there)
#   rerun_*       a run started again after another release (see there)
#   pin_*         the wg and awg in the zip against build.sh's pins (see there)
#   push_newer, up_oddver, tree_link  (see there)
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
[ -n "${RELEASE_TOKEN+x}${FORGEJO_TOKEN+x}${GITHUB_TOKEN+x}" ] && echo "curl RELEASE_TOKEN" >> "$F/env"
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
        # pub_notes: page 1 a published release naming versionCode 5 whose body
        # goes on, after a blank line, with changelog text holding a line
        # "versionCode 9999" (LF and CRLF line ends); page 2 empty
        if [ "$CI_FAKE_MODE" = pub_notes ]; then
            case "$p" in
                *"&page=1") printf '%s\n' '[{"id": 24, "draft": false, "body": "Built by module-release #4.\nversionCode 5\nsha256 0\n\n### Fork fixes after 1.0-ci3\n\n* a fix\nversionCode 9999"}, {"id": 25, "draft": false, "body": "Built by module-release #3.\r\nversionCode 4\r\nsha256 0\r\n\r\nversionCode 9998\r\n"}]' ;;
                *) echo '[]' ;;
            esac
            exit 0
        fi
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
            # a published release has its git tag, at the target commit
            [ "$v" != False ] || git --git-dir="$CI_FAKE_BARE" tag -f "$(cat "$F/tag")" "$(cat "$F/target")" > /dev/null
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
[ -n "\${RELEASE_TOKEN+x}\${FORGEJO_TOKEN+x}\${GITHUB_TOKEN+x}" ] && echo "git RELEASE_TOKEN" >> "\$CI_FAKE/env"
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
# push_race: before the release's first push to the forge, another commit lands on main there
# (a clone of the forge's repo by the real git, not counted in auth). push_lost: the first push
# lands, its reply is lost (git fails)
if [ "\$net" = push ] && [ ! -e "\$CI_FAKE/raced" ]; then
    case "\${CI_FAKE_MODE:-}" in
        push_newer)
            : > "\$CI_FAKE/raced"
            "$(command -v git)" clone -q "\$CI_FAKE_BARE" "\$CI_FAKE/foreign" &&
            printf '{"version": "1.2-ci4", "versionCode": 60}\\n' > "\$CI_FAKE/foreign/update.json" &&
            "$(command -v git)" -C "\$CI_FAKE/foreign" -c user.name=Other -c user.email=other@example.invalid commit -q -am 'update.json: 1.2-ci4 (versionCode 60)' &&
            "$(command -v git)" -C "\$CI_FAKE/foreign" push -q origin HEAD:refs/heads/main || { echo "push_newer: no foreign commit (example)" >&2; exit 1; } ;;
        push_race)
            : > "\$CI_FAKE/raced"
            "$(command -v git)" clone -q "\$CI_FAKE_BARE" "\$CI_FAKE/foreign" &&
            printf 'foreign\\n' > "\$CI_FAKE/foreign/foreign.txt" &&
            "$(command -v git)" -C "\$CI_FAKE/foreign" add foreign.txt &&
            "$(command -v git)" -C "\$CI_FAKE/foreign" -c user.name=Other -c user.email=other@example.invalid commit -q -m 'foreign commit' &&
            "$(command -v git)" -C "\$CI_FAKE/foreign" push -q origin HEAD:refs/heads/main || { echo "push_race: no foreign commit (example)" >&2; exit 1; }
            "$(command -v git)" -C "\$CI_FAKE/foreign" rev-parse HEAD > "\$CI_FAKE/foreign.sha" ;;
        push_lost)
            : > "\$CI_FAKE/raced"
            "$(command -v git)" "\$@" || exit
            echo "fatal: the remote end hung up unexpectedly (example)" >&2; exit 128 ;;
    esac
fi
exec "$(command -v git)" "\$@"
EOF
chmod 755 "$D/bin/git"

for mode in upload_fail patch_lost patch_refused ok post_lost post_lost_two post_lost_nolist post_lost_none after_publish out_link src_planted; do
    R="$D/$mode"; O="$R/work/.ci-out"; mkdir -p "$R/work" "$R/fake"
    if [ "$mode" = out_link ]; then mkdir -p "$R/elsewhere"; ln -s ../elsewhere "$O"; else mkdir -p "$O"; fi
    # what the build step leaves: no upstream note, the module zip
    : > "$O/desc"
    # src_planted: what an older build step wrote, now named by the build user
    if [ "$mode" = src_planted ]; then printf '%040d\n%040d\n' 1 2 > "$O/src"; printf 'x\n' > "$O/merge.bundle"; fi
    git --git-dir="$BARE" show main:module.prop > "$R/module.prop"
    python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    z.write(sys.argv[2], "module.prop"); z.writestr("service.sh", "#!/system/bin/sh\n")' "$O/module.zip" "$R/module.prop"
    head0=$(git --git-dir="$BARE" rev-parse main)
    ( cd "$R" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$D/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        CI_FAKE="$R/fake" CI_FAKE_MODE="$mode" CI_FAKE_BARE="$BARE" \
        FORGEJO_TOKEN="$(printf 'fixture-%s' forge)" GITHUB_TOKEN="$(printf 'fixture-%s' gh)" RELEASE_TOKEN="$(printf 'tok-%s' example)" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$BASE" RUN_NUMBER=3 \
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
        src_planted) echo "$mode: rc=$rc target=$([ "$(cat "$R/fake/target" 2>/dev/null)" = "$BASE" ] && echo base || echo other) draft=$(cat "$R/fake/draft" 2>/dev/null)" ;;
        post_lost*) echo "$mode: rc=$rc deleted=$(sed -n 's#^DELETE /api/v1/repos/o/r##p' "$R/fake/calls" | tr '\n' ' ')posts=$(grep -c '^POST /api/v1/repos/o/r/releases$' "$R/fake/calls") token_in_argv=$tok" ;;
        *) echo "$mode: rc=$rc delete=$del token_in_argv=$tok main_moved=$([ "$head0" != "$(git --git-dir="$BARE" rev-parse main)" ] && echo yes || echo no)" ;;
    esac
done

# up_version: a repo of its own on the fake forge (o/r is mapped to it by its
# own gitconfig), an upstream in a local folder. Main's module.prop holds the
# last release's lines (1.0-ci2, versionCode 5); upstream moved on to 1.1
# (versionCode 3) and main merged it keeping its own lines, as a hand merge
# of the conflict does.
U="$D/up_version"; mkdir -p "$U/work/.ci-out" "$U/fake"
gu() { git -C "$1" -c user.name=Test -c user.email=test@example.invalid "${@:2}"; }
git init -q -b main "$U/up"
printf '%s\n' id=demo name=Demo version=1.0 versionCode=3 > "$U/up/module.prop"
gu "$U/up" add -A; gu "$U/up" commit -q -m 'upstream 1.0'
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
# the build step as root, after a build user that planted links: setpriv
# runs only the build user's bash (as this user), and only with the options
# that drop root (--reuid=1000 --regid=1000 --clear-groups), never `kill -9 -- -1`;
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
for mode in links_desc links_out build_fail; do
    B="$D/$mode"; mkdir -p "$B/repo/.forgejo" "$B/other"
    printf 'secret-example\n' > "$B/secret"; printf 'victim-example\n' > "$B/victim"
    cp "$S" "$B/repo/.forgejo/module-ci.sh"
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
    : > "$B/setpriv.log"
    ( cd "$B" && env PATH="$D/bin:$PATH" SETPRIV_LOG="$B/setpriv.log" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$D/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$(git -C "$B/repo" rev-parse HEAD)" \
        bash "$S" build "$B/repo" > "$B/log" 2>&1 )
    rc=$?
    d="$B/repo/.ci-out/desc"
    if [ -L "$d" ]; then k="link"; elif [ -f "$d" ]; then k="file"; else k="none"; fi
    echo "$mode setpriv: builds=$(grep -cxF -e "--reuid=1000 --regid=1000 --clear-groups bash $B/repo/.forgejo/module-ci.sh build-user $B/repo" "$D/setpriv.log") kills=$(grep -cx -e '--reuid=1000 --regid=1000 --clear-groups kill -9 -- -1' "$B/setpriv.log")"
    echo "$mode: rc=$rc secret=$(head -n1 "$B/secret" | tr -cd '[:print:]') victim=$(head -n1 "$B/victim" | tr -cd '[:print:]') desc=$k desc_secret=$(cat "$d" 2>/dev/null | grep -c secret-example) other=$(find "$B/other" -mindepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
done

# up_*: an upstream that moved on to 1.1 (versionCode, name and update.json
# bumped, a new file b) after the fork released 1.0-ci2. Each scenario: up/
# (upstream), repo/ (the fork, SCRIPT as its module-ci.sh), forge.git (main =
# the fork).
rs_repos() {  # rs_repos DIR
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
    gu "$1/repo" add -A; gu "$1/repo" commit -q -m 'fork, release 1.0-ci2'
    sed -i 's/^name=.*/name=Demo Two/; s/^version=.*/version=1.1/; s/^versionCode=.*/versionCode=4/' "$1/up/module.prop"
    printf '{"version": "1.1"}\n' > "$1/up/update.json"; printf 'b\n' > "$1/up/b"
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
        CI_FAKE="$1/fake" CI_FAKE_MODE="${RS_MODE:-ok}" CI_FAKE_BARE="$1/forge.git" \
        RELEASE_TOKEN="$(printf 'tok-%s' example)" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$RS_BASE" RUN_NUMBER="${RS_RUN:-3}" \
        bash "$S" release "$1/repo" > "$1/release.log" 2>&1 )
}
rs_merge() {  # rs_merge DIR - main merges upstream by hand (main's version lines kept) and pushes
    gu "$1/repo" fetch -q "$1/up" main; gu "$1/repo" merge -q --no-ff --no-edit -s ours FETCH_HEAD
    RS_BASE=$(git -C "$1/repo" rev-parse HEAD); git -C "$1/repo" push -q "$1/forge.git" main
}
R="$D/up_new"; mkdir -p "$R/fake"; rs_repos "$R"; : > "$R/setpriv.log"
rs_build "$R"; brc=$?
echo "up_new: build_rc=$brc refused=$(grep -c 'has new commits' "$R/build.log") builds=$(grep -c ' build-user ' "$R/setpriv.log") main_at_base=$([ "$(git -C "$R/repo" rev-parse HEAD)" = "$RS_BASE" ] && echo yes || echo no) zip=$([ -f "$R/repo/.ci-out/module.zip" ] && echo yes || echo no)"
# up_merged / json_reject: main merged upstream by hand. json_reject: the forge
# refuses only the update.json commit (pre-receive hook of the local bare repo)
for mode in up_merged json_reject; do
    R="$D/$mode"; mkdir -p "$R/fake"; rs_repos "$R"; rs_merge "$R"
    if [ "$mode" = json_reject ]; then
        cat > "$R/forge.git/hooks/pre-receive" <<'EOF'
#!/bin/sh
while read -r old new ref; do
    case "$(git log -1 --format=%s "$new")" in "update.json:"*) echo "rejected (example)" >&2; exit 1 ;; esac
done
exit 0
EOF
        chmod 755 "$R/forge.git/hooks/pre-receive"
    fi
    rs_build "$R"; brc=$?
    rs_release "$R"; rrc=$?
    uj=$(git --git-dir="$R/forge.git" show main:update.json | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d.get("version"), d.get("versionCode"))')
    case "$mode" in
        up_merged) echo "$mode: build_rc=$brc release_rc=$rrc released=$uj target=$([ "$(cat "$R/fake/target" 2>/dev/null)" = "$RS_BASE" ] && echo base || echo other) main_parent=$([ "$(git --git-dir="$R/forge.git" rev-parse main^)" = "$RS_BASE" ] && echo base || echo other) desc=$(grep -c 'up@main' "$R/repo/.ci-out/desc")" ;;
        *) echo "$mode: build_rc=$brc release_rc=$rrc deleted=$(sed -n 's#^DELETE /api/v1/repos/o/r##p' "$R/fake/calls" | tr '\n' ' ')patches=$(grep -c '^PATCH ' "$R/fake/calls") main_at_base=$([ "$(git --git-dir="$R/forge.git" rev-parse main)" = "$RS_BASE" ] && echo yes || echo no) update_json_main=$(git --git-dir="$R/forge.git" show main:update.json | grep -c '1.0-ci2') pushes=$(grep -c '^git push ' "$R/fake/auth")" ;;
    esac
done
# push_race / push_lost: main merged upstream by hand (as up_merged); the git stub lands a foreign
# commit on main before the first push of update.json (push_race), or loses the first push's reply
# (push_lost). Every commit on main since the dispatched one, newest first, by its subject
# Both with RELEASE_NOTES_PATH (and a CHANGELOG.md section after 1.0-ci2): the redo writes the notes
# file again on the new tip, the commit on main holds it next to update.json
for mode in push_race push_lost; do
    R="$D/$mode"; mkdir -p "$R/fake"; rs_repos "$R"
    printf '%s\n' CHANGELOG_PATH=CHANGELOG.md RELEASE_NOTES_PATH=RELEASE_NOTES.md >> "$R/repo/.forgejo/module-ci.conf"
    printf '%s\n' '# Changelog' '' '### Fork fixes after 1.0-ci2' '' '* a fix' > "$R/repo/CHANGELOG.md"
    gu "$R/repo" add -A; gu "$R/repo" commit -q -m 'changelog'; rs_merge "$R"
    rs_build "$R"; brc=$?
    RS_MODE=$mode rs_release "$R"; rrc=$?
    uj=$(git --git-dir="$R/forge.git" show main:update.json | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d.get("version"), d.get("versionCode"))')
    subj=$(git --git-dir="$R/forge.git" log --format=%s "$RS_BASE..main" | tr '\n' '|' | sed 's/|$//')
    echo "$mode: build_rc=$brc release_rc=$rrc released=$uj pushes=$(grep -c '^git push ' "$R/fake/auth") main=$subj foreign_kept=$([ -s "$R/fake/foreign.sha" ] && git --git-dir="$R/forge.git" merge-base --is-ancestor "$(cat "$R/fake/foreign.sha")" main && echo yes || echo no) module_prop=$(git --git-dir="$R/forge.git" show main:module.prop | grep -E '^(version|versionCode)=' | tr '\n' ' ' | sed 's/ $//') notes=$([ "$(git --git-dir="$R/forge.git" show main:RELEASE_NOTES.md 2>/dev/null)" = "$(printf '%s\n' '### Fork fixes after 1.0-ci2' '' '* a fix')" ] && echo section || echo no) changelog=$(git --git-dir="$R/forge.git" show main:update.json | python3 -I -c 'import json, sys; print(json.load(sys.stdin).get("changelog"))' | sed "s|^$FORGE/o/r/||") files=$(git --git-dir="$R/forge.git" diff-tree --no-commit-id --name-only -r main | tr '\n' ',' | sed 's/,$//')"
done
# push_newer: as push_race, the foreign commit is a newer release's update.json (versionCode 60)
# up_oddver: main merged an upstream commit whose version= line is no plain version
# tree_link: a commit of main holds a symlink to a file outside the tree
for mode in push_newer up_oddver tree_link; do
    R="$D/$mode"; mkdir -p "$R/fake"; rs_repos "$R"
    if [ "$mode" = up_oddver ]; then
        sed -i 's/^version=.*/version=1.2 see example.invalid/' "$R/up/module.prop"; gu "$R/up" commit -q -am 'upstream 1.2'
    fi
    rs_merge "$R"
    if [ "$mode" = tree_link ]; then
        echo private-example > "$R/outside"; ln -s "$R/outside" "$R/repo/logo"
        gu "$R/repo" add logo; gu "$R/repo" commit -q -m 'a logo'
        RS_BASE=$(git -C "$R/repo" rev-parse HEAD); git -C "$R/repo" push -q "$R/forge.git" main
    fi
    rs_build "$R"; brc=$?; rrc=-
    [ "$mode" = tree_link ] || { RS_MODE=$mode rs_release "$R"; rrc=$?; }
    uj=$(git --git-dir="$R/forge.git" show main:update.json | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d.get("version"), d.get("versionCode"))')
    echo "$mode: build_rc=$brc release_rc=$rrc builds=$(grep -c '==> building .* as uid' "$R/build.log") posts=$(cat "$R/fake/calls" 2>/dev/null | grep -c '^POST /api/v1/repos/o/r/releases$') update_json=$uj"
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
# cmd_files*: the runner's file-command files in a folder of their own (mode 755, as the runner's is);
# build() writes the mode of the env file it sees to $OUT/mode
for mode in cmd_files cmd_files_ok cmd_files_noenv cmd_files_dir; do
    B="$D/$mode"; A="$B/act/workflow"; mkdir -p "$B/repo/.forgejo" "$A"; chmod 755 "$B/act" "$A"
    [ "$mode" = cmd_files_dir ] && chmod 777 "$A"
    cp "$S" "$B/repo/.forgejo/module-ci.sh"
    for f in envs.txt pathcmd.txt outputcmd.txt statecmd.txt SUMMARY.md; do : > "$A/$f"; chmod 666 "$A/$f"; done
    # @A@: the files' folder (build() gets no variable from here); @W@: what build() writes into them
    cat > "$B/repo/.forgejo/module-ci.conf" <<'EOF'
build() {
    stat -c %a '@A@/envs.txt' > "$OUT/mode"
    @W@
    printf x > "$OUT/module.zip"
}
EOF
    w=":"; [ "$mode" = cmd_files ] && w="echo BASH_ENV=/tmp/example.sh >> '@A@/envs.txt'; echo /tmp/example-bin >> '@A@/pathcmd.txt'"
    sed -i "s|@W@|$w|; s|@A@|$A|g" "$B/repo/.forgejo/module-ci.conf"
    printf 'id=demo\n' > "$B/repo/module.prop"
    git -C "$B/repo" init -q -b main; git -C "$B/repo" add -A; gu "$B/repo" commit -q -m seed
    : > "$B/setpriv.log"
    cf=(GITHUB_ENV="$A/envs.txt" GITHUB_PATH="$A/pathcmd.txt" GITHUB_OUTPUT="$A/outputcmd.txt" GITHUB_STATE="$A/statecmd.txt" GITHUB_STEP_SUMMARY="$A/SUMMARY.md"
        FORGEJO_ENV="$A/envs.txt" FORGEJO_PATH="$A/pathcmd.txt" FORGEJO_OUTPUT="$A/outputcmd.txt" FORGEJO_STATE="$A/statecmd.txt" FORGEJO_STEP_SUMMARY="$A/SUMMARY.md")
    [ "$mode" = cmd_files_noenv ] && cf=(GITHUB_OUTPUT="$A/outputcmd.txt")
    ( cd "$B" && env PATH="$D/bin:$PATH" SETPRIV_LOG="$B/setpriv.log" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$D/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        GITHUB_ACTIONS=true FORGEJO_ACTIONS=true "${cf[@]}" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$(git -C "$B/repo" rev-parse HEAD)" \
        bash "$S" build "$B/repo" > "$B/log" 2>&1 )
    rc=$?
    echo "$mode: rc=$rc mode_in_build=$(cat "$B/repo/.ci-out/mode" 2>/dev/null) refused=$(grep -c -e "changed the runner's file-command files" -e 'without GITHUB_ENV / GITHUB_PATH' -e 'in a folder only it can write' "$B/log") builds=$(grep -cxF -e "--reuid=1000 --regid=1000 --clear-groups bash $B/repo/.forgejo/module-ci.sh build-user $B/repo" "$D/setpriv.log") kills=$(grep -cx -e '--reuid=1000 --regid=1000 --clear-groups kill -9 -- -1' "$B/setpriv.log")"
done

# up_moved_base: upstream moves between the build step's check and the release
# step's fetch (it merges an older commit of main, as a merged pull request does)
R="$D/up_moved_base"; mkdir -p "$R/fake"; rs_repos "$R"
F1=$RS_BASE
gu "$R/repo" fetch -q "$R/up" main; gu "$R/repo" merge -q --no-ff --no-edit -s ours FETCH_HEAD
RS_BASE=$(git -C "$R/repo" rev-parse HEAD); git -C "$R/repo" push -q "$R/forge.git" main
rs_build "$R"; brc=$?
gu "$R/up" fetch -q "$R/repo" "$F1"; gu "$R/up" merge -q --no-ff --no-edit -s ours FETCH_HEAD
rs_release "$R"; rrc=$?
git -C "$R/repo" fetch -q "$R/up" main
echo "up_moved_base: build_rc=$brc bases=$(git -C "$R/repo" merge-base --all FETCH_HEAD "$RS_BASE" | grep -c .) release_rc=$rrc calls=$(cat "$R/fake/calls" 2>/dev/null | grep -c .) refused=$(grep -c 'several merge bases' "$R/release.log")"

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
#   vc_notes      update.json 5, published bodies name versionCode 5 and 4 in
#                 their first paragraph and 9999 / 9998 in changelog text after
#                 a blank line: 6, the changelog text does not count
# notes_*: the release body's changelog section (CHANGELOG_PATH=CHANGELOG.md),
# update.json naming the last release 1.0-ci4. Prints the run's exit code, and
# of the body: its header lines' versionCode lines, whether it holds the
# section and the sections around it
#   notes_ok      CHANGELOG.md has "### Fork fixes after 1.0-ci4" (with
#                 backticks, $, quotes and a "versionCode 9999" line) between
#                 an older fork section and a "---" line: that section only
#   notes_none    no section after 1.0-ci4: the body is the header alone
#   notes_real    (with TREE) TREE's CHANGELOG.md, update.json naming the
#                 version of its newest "Fork fixes after" heading: that section
#   notes_big     the section holds 25000 non-ASCII characters (150000 JSON-escaped,
#                 over Linux's 128 KiB for one argument): published, the section cut
#                 at 60000 escaped characters
#   notes_file    as notes_ok with RELEASE_NOTES_PATH=RELEASE_NOTES.md, main's
#                 RELEASE_NOTES.md holding an older text: the update.json commit
#                 writes the section to it, update.json's changelog names it on main
#   notes_file_new  the same, no RELEASE_NOTES.md on main yet: the commit adds it
#   notes_file_none as notes_none with RELEASE_NOTES_PATH: no section, so the whole
#                 CHANGELOG.md at the released commit as before, the older file left
# A notes_* scenario also prints a "<scenario>_feed:" line: what update.json's
# changelog names (commit = CHANGELOG.md at the released commit, notes =
# RELEASE_NOTES.md on main), what main's RELEASE_NOTES.md holds (section = the
# body's section, old = the older text, none), the commits and files main gained
for mode in vc_ok vc_lowered vc_published vc_nojson vc_nokey vc_badjson vc_badvc vc_listfail vc_notes notes_ok notes_none notes_real notes_big notes_file notes_file_new notes_file_none; do
    [ "$mode" = notes_real ] && [ -z "$TREE" ] && continue
    R="$D/$mode"; mkdir -p "$R/seed/.forgejo" "$R/work/.ci-out" "$R/fake"
    printf '%s\n' ZIP_PREFIX=demo VERSION_CODE_FLOOR=1 VERSION_CODE_OFFSET=1 UPDATE_JSON_PATH=update.json SYNC_ROOT_PROP=module.prop CHANGELOG_PATH=CHANGELOG.md 'build() { :; }' > "$R/seed/.forgejo/module-ci.conf"
    case "$mode" in notes_file*) echo RELEASE_NOTES_PATH=RELEASE_NOTES.md >> "$R/seed/.forgejo/module-ci.conf" ;; esac
    case "$mode" in notes_file|notes_file_none) printf '%s\n' 'old notes' > "$R/seed/RELEASE_NOTES.md" ;; esac
    nv=1.0-ci4
    # shellcheck disable=SC2016 # the changelog text as written: $HOME and backticks stay
    case "$mode" in
        notes_ok|notes_file|notes_file_new|vc_*) printf '%s\n' '# Changelog' '' '## 1.0' '' '* upstream text' '' '### Fork fixes after 1.0-ci3' '' '* an older fix' '' '### Fork fixes after 1.0-ci4' '' '* **A `ctl.sh` fix** - "quoted" and $HOME stay as they are' 'versionCode 9999' '' '---' '' '## 0.9' '' '* oldest' > "$R/seed/CHANGELOG.md" ;;
        notes_none|notes_file_none) printf '%s\n' '# Changelog' '' '### Fork fixes after 1.0-ci3' '' '* an older fix' > "$R/seed/CHANGELOG.md" ;;
        notes_big) { printf '%s\n' '# Changelog' '' '### Fork fixes after 1.0-ci4' '' '* a fix'
            python3 -I -c 'print("\n".join("\u2014" * 100 for _ in range(250)))'; printf '%s\n' '' '---' '' '## 0.9'; } > "$R/seed/CHANGELOG.md" ;;
        notes_real) cp "$TREE/CHANGELOG.md" "$R/seed/CHANGELOG.md"
            # the newest: the last such heading of the first part between "---"
            # lines that has one (an upstream section without fork fixes may come first)
            nv=$(awk '/^---/ { if (v != "") exit; next } sub(/^### Fork fixes after /, "") { v = $0 } END { print v }' "$TREE/CHANGELOG.md") ;;
    esac
    vc=5; [ "$mode" = vc_lowered ] && vc=3
    printf '%s\n' id=demo name=Demo version=1.0-ci4 "versionCode=$vc" "updateJson=$FORGE/o/r/raw/branch/main/update.json" > "$R/seed/module.prop"
    case "$mode" in
        vc_nojson) : ;;
        vc_nokey) printf '{}\n' > "$R/seed/update.json" ;;
        vc_badjson) printf 'version 1.0-ci4\n' > "$R/seed/update.json" ;;
        vc_badvc) printf '{"version": "1.0-ci4", "versionCode": "7"}\n' > "$R/seed/update.json" ;;
        *) printf '{"version": "%s", "versionCode": 5}\n' "$nv" > "$R/seed/update.json" ;;
    esac
    git -C "$R/seed" init -q -b main; git -C "$R/seed" add -A; gu "$R/seed" commit -q -m seed
    git init -q --bare -b main "$R/forge.git"; git -C "$R/seed" push -q "$R/forge.git" main
    VB=$(git -C "$R/seed" rev-parse HEAD)
    printf '[url "%s"]\n\tinsteadOf = %s/o/r.git\n' "$R/forge.git" "$FORGE" > "$R/gitconfig"
    : > "$R/work/.ci-out/desc"
    python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as z:
    z.write(sys.argv[2], "module.prop")' "$R/work/.ci-out/module.zip" "$R/seed/module.prop"
    pv=""; [ "$mode" = vc_published ] && pv=6
    fm=ok; [ "$mode" = vc_listfail ] && fm=pub_fail; [ "$mode" = vc_notes ] && fm=pub_notes
    ( cd "$R" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$R/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        CI_FAKE="$R/fake" CI_FAKE_MODE="$fm" CI_FAKE_BARE="$R/forge.git" CI_FAKE_PUBVC="$pv" \
        RELEASE_TOKEN="$(printf 'tok-%s' example)" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$VB" RUN_NUMBER=5 \
        bash "$S" release "$R/work" > "$R/log" 2>&1 )
    rc=$?
    uj=$(git --git-dir="$R/forge.git" show main:update.json 2>/dev/null | python3 -I -c 'import json, sys
try: print(json.load(sys.stdin).get("versionCode"))
except Exception: print("-")')
    case "$mode" in
        notes_*)
            # the body as posted: header (first paragraph) versionCode lines, the
            # section asked for, the sections around it
            nb=$(python3 -I -c 'import json, sys
b = json.load(open(sys.argv[1]))["body"]; head, _, rest = b.partition("\n\n")
vc = ",".join(l.split()[1] for l in head.splitlines() if l.startswith("versionCode "))
want = "### Fork fixes after " + sys.argv[2]
sec = [s for s in rest.split("\n\n") if s]
print("header_vc=%s section=%s first=%s older=%s other=%s chars=%d" % (vc, "yes" if rest.startswith(want + "\n") else "no" if not rest else "other",
    "yes" if sys.argv[3] and sys.argv[3] in rest else "no", "yes" if "an older fix" in rest else "no", "yes" if ("## 0.9" in rest or "---" in rest or "upstream text" in rest or "## 2.9.4" in rest) else "no", len(rest)))' "$R/fake/post.json" "$nv" "$(sed -n "/^### Fork fixes after $nv\$/,/^\* /p" "$R/seed/CHANGELOG.md" | tail -n 1)" 2>&1)
            [ "$mode" = notes_big ] && nb=$(python3 -I -c 'import json, sys
rest = json.load(open(sys.argv[1]))["body"].partition("\n\n")[2]; e = len(json.dumps(rest)) - 2
print("section=%s cut=%s" % ("yes" if rest.startswith("### Fork fixes after 1.0-ci4\n\n* a fix\n") else "no", "yes" if 59000 < e <= 60000 else "no:%d" % e))' "$R/fake/post.json" 2>&1)
            echo "$mode: rc=$rc $nb"
            fd=$(git --git-dir="$R/forge.git" show main:update.json | python3 -I -c 'import json, subprocess, sys
forge, vb, gd, post = sys.argv[1:]
c = json.load(sys.stdin).get("changelog")
kind = {forge + "/o/r/raw/commit/" + vb + "/CHANGELOG.md": "commit", forge + "/o/r/raw/branch/main/RELEASE_NOTES.md": "notes"}.get(c, "other:%s" % c)
r = subprocess.run(["git", "--git-dir=" + gd, "show", "main:RELEASE_NOTES.md"], capture_output=True)
rest = json.load(open(post))["body"].partition("\n\n")[2]
f = "none" if r.returncode else "section" if rest and r.stdout.decode() == rest + "\n" else "old" if r.stdout == b"old notes\n" else "other"
n = subprocess.run(["git", "--git-dir=" + gd, "rev-list", "--count", vb + "..main"], capture_output=True, text=True).stdout.strip()
fs = subprocess.run(["git", "--git-dir=" + gd, "diff", "--name-only", vb, "main"], capture_output=True, text=True).stdout.split()
print("changelog=%s file=%s commits=%s files=%s" % (kind, f, n, ",".join(sorted(fs))))' "$FORGE" "$VB" "$R/forge.git" "$R/fake/post.json" 2>&1)
            echo "${mode}_feed: $fd" ;;
        *) echo "$mode: rc=$rc posts=$(cat "$R/fake/calls" 2>/dev/null | grep -c '^POST /api/v1/repos/o/r/releases$') update_json_vc=$uj zip_vc=$(unzip -p "$R/fake/asset" module.prop 2>/dev/null | sed -n 's/^versionCode=//p')" ;;
    esac
done

# rerun_*: a run started again keeps its commit and its run number; main has moved on. In each, run 3
# is for commit A of main and fails at the upload (nothing published); prints the last run's exit
# code, its release POSTs, and what main's update.json names afterwards.
#   rerun_old       commit B lands and run 4 releases it, then run 3 again: refused, or a phone with
#                   B takes A as an update
#   rerun_untagged  the same, the release of B and its tag deleted by hand since: update.json's
#                   commit still tells
#   rerun_nofeed    the same, the forge refused run 4's update.json commit: the tag still tells
#   rerun_same      nothing landed since: run 3 again releases A
#   rerun_landed    commit B landed since, not released: no phone has it, run 3 again releases A
#   rerun_restored  after the release of B a new commit C puts A's files back: run 5 releases it
#   rerun_waiting   run 4 (commit B) waits while run 3 releases A; C lands before run 3's update.json
#                   commit: run 4 still releases B
rs_commit() {  # rs_commit DIR TEXT - a new commit on the forge's main whose file a holds TEXT
    gu "$1/repo" fetch -q "$1/forge.git" main; gu "$1/repo" checkout -q -B main FETCH_HEAD
    printf '%s\n' "$2" > "$1/repo/a"; gu "$1/repo" commit -q -am "a: $2"
    git -C "$1/repo" push -q "$1/forge.git" main; RS_BASE=$(git -C "$1/repo" rev-parse HEAD)
}
rs_run() {  # rs_run DIR RUN COMMIT [MODE] - a whole run (build and release step), its fake forge state new
    rm -rf "$1/fake"; mkdir -p "$1/fake"; RS_BASE=$3
    rs_build "$1" && RS_RUN=$2 RS_MODE=${4:-ok} rs_release "$1"
}
for mode in rerun_old rerun_untagged rerun_nofeed rerun_same rerun_landed rerun_restored rerun_waiting; do
    R="$D/$mode"; mkdir -p "$R"; rs_repos "$R"; rs_merge "$R"; A=$RS_BASE; first=-
    [ "$mode" = rerun_waiting ] || { rs_run "$R" 3 "$A" upload_fail; first=$?; }
    [ "$mode" = rerun_same ] || { rs_commit "$R" fixed; B=$RS_BASE; }
    case "$mode" in
        rerun_nofeed)
            printf '#!/bin/sh\nexit 1\n' > "$R/forge.git/hooks/pre-receive"; chmod 755 "$R/forge.git/hooks/pre-receive"
            rs_run "$R" 4 "$B"; rm -f "$R/forge.git/hooks/pre-receive" ;;
        rerun_old|rerun_untagged|rerun_restored) rs_run "$R" 4 "$B" ;;
        rerun_waiting) rs_commit "$R" later; rs_run "$R" 3 "$A"; first=$? ;;
    esac
    case "$mode" in
        rerun_untagged) git --git-dir="$R/forge.git" tag -d v1.1-ci4 > /dev/null; rs_run "$R" 3 "$A" ;;
        rerun_restored) rs_commit "$R" a; rs_run "$R" 5 "$RS_BASE" ;;
        rerun_waiting) rs_run "$R" 4 "$B" ;;
        *) rs_run "$R" 3 "$A" ;;
    esac
    rc=$?
    echo "$mode: first_rc=$first rc=$rc posts=$(cat "$R/fake/calls" 2>/dev/null | grep -c '^POST /api/v1/repos/o/r/releases$') update_json=$(git --git-dir="$R/forge.git" show main:update.json | python3 -I -c 'import json, sys; d = json.load(sys.stdin); print(d["version"], d["versionCode"])')"
done

# pin_*: main holds made-up system/bin/wg and awg and a build.sh with their sha256 as this repo's
# build.sh writes them; the zip as each scenario says. Prints the exit code and the release POSTs.
#   pin_ok       the pinned files: released
#   pin_wg, pin_awg  the zip holds another wg / awg, the tree the pinned ones: refused
#   pin_tree     tree and zip hold the same wg, not the pinned one: refused
#   pin_absent   the zip holds no awg, the tree does: refused
#   pin_unread   build.sh has no line for awg: refused
#   pin_two      build.sh has two lines for awg: refused
#   pin_nobuild  no build.sh: refused
#   pin_real, pin_real_bad  (with TREE) TREE's build.sh and the zip its build() makes: released; the
#                same with one byte more in wg: refused (after the build scenario)
pin_run() {  # pin_run DIR - commits DIR/seed as main and releases DIR/work/.ci-out/module.zip
    git -C "$1/seed" init -q -b main; git -C "$1/seed" add -A; gu "$1/seed" commit -q -m seed
    git init -q --bare -b main "$1/forge.git"; git -C "$1/seed" push -q "$1/forge.git" main
    printf '[url "%s"]\n\tinsteadOf = %s/o/r.git\n' "$1/forge.git" "$FORGE" > "$1/gitconfig"
    : > "$1/work/.ci-out/desc"
    ( cd "$1" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" GIT_CONFIG_GLOBAL="$1/gitconfig" GIT_CONFIG_NOSYSTEM=1 \
        CI_FAKE="$1/fake" CI_FAKE_MODE=ok CI_FAKE_BARE="$1/forge.git" \
        RELEASE_TOKEN="$(printf 'tok-%s' example)" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$(git -C "$1/seed" rev-parse HEAD)" RUN_NUMBER=3 \
        bash "$S" release "$1/work" > "$1/log" 2>&1 )
    echo "${1##*/}: rc=$? posts=$(cat "$1/fake/calls" 2>/dev/null | grep -c '^POST /api/v1/repos/o/r/releases$') named=$(grep -c '^ERROR: .*system/bin/' "$1/log")"
}
pin_seed() {  # pin_seed DIR - the folders and the CI settings
    mkdir -p "$1/seed/.forgejo" "$1/work/.ci-out" "$1/fake"
    cp "$D/seed/.forgejo/module-ci.conf" "$1/seed/.forgejo/"; cp "$D/seed/module.prop" "$D/seed/update.json" "$1/seed/"
}
for mode in pin_ok pin_wg pin_awg pin_tree pin_absent pin_unread pin_two pin_nobuild; do
    R="$D/$mode"; pin_seed "$R"; b="$R/seed/system/bin"; mkdir -p "$b"
    printf 'wg example\n' > "$b/wg"; printf 'awg example\n' > "$b/awg"
    pw=$(sha256sum "$b/wg" | cut -d' ' -f1); pa=$(sha256sum "$b/awg" | cut -d' ' -f1)
    [ "$mode" = pin_nobuild ] || printf '%s\n' '#!/bin/sh' '# SHA-256 of the release files:' "#   wg  $pw" "#   awg $pa" 'exit 0' > "$R/seed/build.sh"
    case "$mode" in
        pin_unread) sed -i '/^#   awg /d' "$R/seed/build.sh" ;;
        pin_two) printf '#   awg %064d\n' 0 >> "$R/seed/build.sh" ;;
        pin_tree) printf 'other\n' >> "$b/wg" ;;
    esac
    cp -R "$R/seed" "$R/zip"
    case "$mode" in
        pin_wg|pin_awg) printf 'other\n' >> "$R/zip/system/bin/${mode#pin_}" ;;
        pin_absent) rm -f "$R/zip/system/bin/awg" ;;
    esac
    ( cd "$R/zip" && zip -qr9 -X "$R/work/.ci-out/module.zip" module.prop system )
    pin_run "$R"
done

# xenv: release mode drops environment entries whose names are no shell identifier (X-TOKEN=...);
# the start block cut from SCRIPT, then a child (env) that records its environment
XW="$D/release-xenv"; rm -rf "$XW"; mkdir -p "$XW"
{ echo 'set -euo pipefail'; sed -n '/^# bash hands environment entries whose names are no shell identifier/,/^fi$/p' "$S"; echo 'env > "$XENV_OUT"'; } > "$XW/x.sh"
(cd "$XW" && env 'X-TOKEN=fixture' 'A.B-TOKEN=fixture' XENV_OUT="$XW/env" bash "$XW/x.sh" release) > "$XW/err" 2>&1
xr=$?
echo "xenv: rc=$xr kept=$(grep -c '^XENV_OUT=' "$XW/env" 2>/dev/null) dropped_in_child=$(grep -c -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env" 2>/dev/null)"

if [ -n "$TREE" ]; then
    W="$D/build"; mkdir -p "$W"
    tar -C "$TREE" --exclude=./.git --exclude=./tests/.run -cf - . | tar -C "$W" -xf -
    rm -rf "$W/.ci-out"; mkdir -p "$W/.ci-out"
    ( cd "$W" && env PATH="$D/bin:$PATH" HOME="$D/home" TMPDIR="$D/tmp" SERVER_URL="$FORGE" REPOSITORY=o/r BASE_SHA="$BASE" \
        bash "$S" build-user "$W" > "$D/build.log" 2>&1 )
    rc=$?
    echo "build: rc=$rc top=$(unzip -Z1 "$W/.ci-out/module.zip" 2>/dev/null | cut -d/ -f1 | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//')"
    for mode in pin_real pin_real_bad; do
        R="$D/$mode"; pin_seed "$R"; cp "$TREE/build.sh" "$R/seed/"
        cp "$W/.ci-out/module.zip" "$R/work/.ci-out/module.zip"
        if [ "$mode" = pin_real_bad ]; then
            mkdir -p "$R/zip/system/bin"; { cat "$TREE/system/bin/wg"; printf x; } > "$R/zip/system/bin/wg"
            ( cd "$R/zip" && zip -q9 -X "$R/work/.ci-out/module.zip" system/bin/wg )
        fi
        pin_run "$R"
    done
fi
