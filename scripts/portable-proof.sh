#!/bin/bash -p
# Run on an Apple silicon Mac with trusted, prebuilt inputs. The manifest
# verifies package integrity. Authenticate the inputs separately before use.
set +x
# macOS Bash 3.2 may continue past a failed standalone [[ ... ]] even
# with errexit enabled. Every such assertion needs an explicit failure.
set -euo pipefail
umask 077
export LC_ALL=C PATH=/usr/bin:/bin
unset CDPATH GLOBIGNORE PERL5OPT PERL5LIB PERLLIB
shopt -s dotglob nullglob

if [[ $# != 5 ]]; then
    printf '%s\n' 'Usage: portable-proof.sh PACKAGE_DIR RUST_CLIENT SWIFT_CLIENT SWIFT_UIKIT_APP INERT_APP' >&2
    exit 2
fi

# Keep all raw diagnostics, client output and database values private.
exec 3>&2 2>/dev/null
phase="input validation"
work=
finish() {
    local status=$?
    trap - EXIT HUP INT TERM
    if [[ -n $work ]]; then
        cd / || status=1
        if [[ $work == /private/tmp/appsim-proof.???????????? && ! -L $work ]]; then
            /bin/rm -rf "$work" || status=1
        else
            status=1
        fi
    fi
    if [[ $status == 0 ]]; then
        printf '%s\n' 'PASS portable proof, four isolated runs and cleanup verified'
    else
        printf 'FAIL portable proof during %s\n' "$phase" >&3
    fi
    exit "$status"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM

for input in "$@"; do
    [[ $input == /* && $input != / && $input != *$'\n'* && $input != *$'\r'* ]] || exit 1
done
package=${1%/}
rust=$2
swift=$3
positive=${4%/}
negative=${5%/}
for binary in "$rust" "$swift"; do
    [[ -f $binary && ! -L $binary && -x $binary ]] || exit 1
done
[[ -f $package/SHA256SUMS && -f $package/inventory.json ]] || exit 1
for app in "$positive" "$negative"; do
    [[ -f $app/Info.plist && -x $app/Counter ]] || exit 1
done
[[ $(/usr/bin/uname -m) == arm64 && -x /usr/bin/codesign && -d /System/iOSSupport ]] || exit 1
work=$(/usr/bin/mktemp -d /private/tmp/appsim-proof.XXXXXXXXXXXX)
cd "$work"
export HOME="$work" TMPDIR="$work"

sha256() {
    local result
    result=$(/usr/bin/shasum -a 256 < "$1") || return 1
    result=${result%% *}
    [[ $result =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$result"
}

# Enumerate the actual files instead of opening names supplied by a manifest.
# Hash contents separately from modes and directory membership.
snapshot() (
    local tree=$1 out=$2
    [[ -d $tree && ! -L $tree ]] || exit 1
    cd -P "$tree"
    /usr/bin/find . \( ! -type d ! -type f -o -type f ! -links 1 \) -print > "$work/unexpected"
    [[ ! -s $work/unexpected ]] || exit 1
    /usr/bin/find . -type f -exec /usr/bin/shasum -a 256 {} + |
        /usr/bin/sed 's|  \./|  |' | /usr/bin/sort > "$out"
    /usr/bin/find . -exec /usr/bin/stat -f '%p %N' {} + | /usr/bin/sort > "$out.modes"
)

unchanged() {
    snapshot "$1" "$work/current"
    /usr/bin/cmp -s "$2" "$work/current"
    /usr/bin/cmp -s "$2.modes" "$work/current.modes"
}

copy_tree() {
    snapshot "$1" "$work/$3"
    /bin/cp -Rp "$1" "$2"
    unchanged "$2" "$work/$3"
}

phase="package integrity"
install="$work/installed"
copy_tree "$package" "$install" package.files
manifest=$(sha256 "$install/SHA256SUMS")
{
    /bin/cat "$install/SHA256SUMS"
    printf '%s  SHA256SUMS\n' "$manifest"
} | /usr/bin/sort > "$work/expected"
/usr/bin/cmp -s "$work/expected" "$work/package.files"
for file in LICENSE NOTICE inventory.json licenses/rust/COPYRIGHT-library.html; do
    [[ -s $install/$file ]] || exit 1
done
for name in appsim appsim-viewer; do
    binary="$install/bin/$name"
    [[ -x $binary ]] || exit 1
    expected=$(/usr/bin/plutil -extract "artifacts.$name.sha256" raw -o - "$install/inventory.json")
    [[ $(sha256 "$binary") == "$expected" ]] || exit 1
    /usr/bin/codesign --verify --strict "$binary"
done

phase="client and fixture integrity"
rust_hash=$(sha256 "$rust")
swift_hash=$(sha256 "$swift")
[[ $rust_hash != "$swift_hash" ]] || exit 1
/bin/cp -p "$rust" "$work/rust"
/bin/cp -p "$swift" "$work/swift"
for name in rust swift; do
    /usr/bin/codesign --verify --strict "$work/$name"
done
for mode in swift-uikit inert; do
    source=$positive
    if [[ $mode == inert ]]; then source=$negative; fi
    /bin/mkdir "$work/$mode"
    app="$work/$mode/Counter.app"
    copy_tree "$source" "$app" "$mode.files"
    [[ $(/usr/bin/plutil -extract FixtureMode raw -o - "$app/Info.plist") == "$mode" ]] || exit 1
    [[ $(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist") == org.appsim.fixture.counter ]] || exit 1
    /usr/bin/codesign --verify --strict "$app"
done

verify_inputs() {
    unchanged "$install" "$work/package.files"
    unchanged "$work/swift-uikit/Counter.app" "$work/swift-uikit.files"
    unchanged "$work/inert/Counter.app" "$work/inert.files"
    [[ $(sha256 "$work/rust") == "$rust_hash" && $(sha256 "$work/swift") == "$swift_hash" ]] || exit 1
}

# This observer runs only after its client exits. Keep the exact lock names
# local and accept one disposed generation with one dispatched input.
observe_cleanup() {
    local state=$1 lease=$2 db ids lock directory check="$phase"
    phase="$check registry file"
    db="$state/registry.sqlite"
    [[ -d $state && ! -L $state && -f $db && ! -L $db ]] || exit 1
    [[ $(/usr/bin/stat -f '%Lp:%l' "$db") == 600:1 ]] || exit 1
    phase="$check root inventory"
    set -- "$state"/*
    [[ $# == 4 ]] || exit 1
    for directory in locks instances trash; do
        [[ -d $state/$directory && ! -L $state/$directory ]] || exit 1
    done
    phase="$check residual app data"
    set -- "$state/instances"/* "$state/trash"/*
    [[ $# == 0 ]] || exit 1
    phase="$check registry query"
    ids=$(/usr/bin/sqlite3 -batch -bail -readonly -init /dev/null "$db" <<SQL
PRAGMA trusted_schema=OFF;
SELECT CASE
  WHEN (SELECT count(*) FROM instances) != 1 THEN 'instance-count'
  WHEN EXISTS (SELECT 1 FROM prior_runs) OR EXISTS (SELECT 1 FROM events)
       OR EXISTS (SELECT 1 FROM event_counts) THEN 'history'
  WHEN json_extract(record, '$.instance') IS NOT id
       OR json_extract(record, '$.generation') IS NOT generation THEN 'identity'
  WHEN json_extract(record, '$.stage') IS NOT 'exited' THEN 'exit'
  WHEN json_extract(record, '$.reason') IS NOT 'requested' THEN 'stop-reason'
  WHEN json_extract(record, '$.cleanup') IS NOT 'complete'
       OR json_extract(record, '$.evidence.confirmed_ms') IS NULL THEN 'confirmation'
  WHEN name IS NOT NULL OR disposed_at IS NULL
       OR json_extract(record, '$.storage') IS NOT 'disposed' THEN 'disposal'
  WHEN json_extract(record, '$.evidence.interactive_ms') IS NULL THEN 'readiness'
  WHEN $lease != 0 AND (json_extract(record, '$.last_probe_ms') >
       json_extract(record, '$.started_ms') + 30000) IS NOT TRUE THEN 'lease-probe'
  WHEN $lease != 0 AND NOT EXISTS (SELECT 1 FROM operations
       WHERE json_extract(response, '$.value.expires_ms') IS NOT NULL
       AND json_extract(response, '$.value.storage') IS NULL) THEN 'renewal'
  WHEN EXISTS (SELECT 1 FROM operations WHERE state IS NOT 'complete') THEN 'unfinished-operation'
  WHEN EXISTS (SELECT 1 FROM operations WHERE target IS NOT i.id
       OR generation IS NOT i.generation) THEN 'operation-target'
  WHEN (SELECT count(*) FROM operations WHERE json_extract(response, '$.value.dispatched') = 1) != 1
       THEN 'dispatch-count'
  WHEN NOT EXISTS (SELECT 1 FROM operations WHERE id = json_extract(i.record, '$.operation'))
       THEN 'launch-receipt'
  WHEN NOT EXISTS (SELECT 1 FROM operations WHERE json_extract(response, '$.value.storage') = 'disposed')
       THEN 'disposal-receipt'
  ELSE id || ':' || generation END
FROM (SELECT 1) LEFT JOIN instances AS i ON 1 LIMIT 1;
SQL
    )
    # Never forward arbitrary database output, even on malformed input.
    case $ids in
        instance-count|history|identity|exit|stop-reason|confirmation|disposal|readiness|lease-probe|renewal|\
        unfinished-operation|operation-target|dispatch-count|launch-receipt|disposal-receipt)
            phase="$check $ids"
            return 1 ;;
    esac
    [[ $ids =~ ^[0-9a-f]{32}:[0-9a-f]{32}$ ]] || exit 1
    phase="$check lock inventory"
    set -- "$state/locks"/*
    [[ $# == 3 ]] || exit 1
    for lock in "${ids%:*}.owner" "${ids#*:}.parent" "${ids#*:}.gate"; do
        lock="$state/locks/$lock"
        [[ -f $lock && ! -L $lock && ! -s $lock ]] || exit 1
        [[ $(/usr/bin/stat -f '%Lp:%l' "$lock") == 600:1 ]] || exit 1
    done
}

run_case() {
    local name=$1 mode=$2 lease=$3 root="$work/$1-$2" app="$work/$2/Counter.app" status=0
    local result=unexpected
    phase="$name $mode execution"
    /bin/mkdir "$root" "$root/home" "$root/empty" "$root/tmp" "$root/state"
    (
        cd "$root" || exit 2
        exec /usr/bin/env -i HOME="$root/home" PATH="$root/empty" TMPDIR="$root/tmp/" \
            LANG=en_US.UTF-8 DEVELOPER_DIR="$root/missing" APPSIM_RUST_ROOT="$root/state" \
            APPSIM_VERIFY_LEASE="$lease" "$work/$name" "$install/bin/appsim" "$app"
    ) 3>&- </dev/null >"$root/out" 2>"$root/err" || status=$?
    phase="$name $mode expected output"
    if [[ $mode == inert ]]; then
        printf '%s\n' 'Error: "effect missing"' > "$root/expected"
        if [[ $status == 1 && ! -s $root/out ]] && /usr/bin/cmp -s "$root/expected" "$root/err"; then
            result=verified
        fi
    else
        {
            printf '%s\n' 'Observed a responsive UI past the original lease'
            if [[ $name == rust ]]; then printf '%s: ' "$app"; fi
            printf '%s\n' '0 to 1, green PNG marker, stopped and disposed'
        } > "$root/expected"
        if [[ $status == 0 && ! -s $root/err ]] && /usr/bin/cmp -s "$root/expected" "$root/out"; then
            result=verified
        fi
    fi
    # A client can fail before sending a touch or finishing disposal. Keep
    # its failure class alongside the independent observer's first finding.
    if [[ $result != verified ]]; then
        case $(/usr/bin/head -c 128 "$root/err") in
            'Error: ClientError("busy")') result=busy ;;
            'Error: ClientError("stale_geometry")') result=stale-geometry ;;
            'Error: ClientError("deadline")'|'Error: "bridge disconnected or timed out"') result=deadline ;;
            'Error: ClientError("disconnected")') result=disconnected ;;
            'Error: "request rejected"') result=rejected ;;
            'Error: "launch failed:'*|'Error: "counter unavailable"') result=unavailable ;;
            'Error: "cleanup failed"'|'Error: "cleanup not confirmed"'|'Error: "stop unconfirmed"') result=cleanup ;;
        esac
    fi
    phase="$name $mode cleanup (client $status $result)"
    observe_cleanup "$root/state" "$lease"
    phase="$name $mode input integrity"
    verify_inputs
    phase="$name $mode client result ($status $result)"
    [[ $result == verified ]] || exit 1
    printf 'PASS %s %s, client result and cleanup verified\n' "$name" "$mode"
}

verify_inputs
printf 'macOS %s arm64\n' "$(/usr/bin/sw_vers -productVersion)"
printf 'SHA256 package-manifest %s\nSHA256 rust %s\nSHA256 swift %s\n' "$manifest" "$rust_hash" "$swift_hash"
printf 'SHA256 swift-uikit-files %s\nSHA256 inert-files %s\n' "$(sha256 "$work/swift-uikit.files")" "$(sha256 "$work/inert.files")"
for name in rust swift; do
    run_case "$name" swift-uikit 1
    run_case "$name" inert 0
done
phase="original input integrity"
unchanged "$package" "$work/package.files"
unchanged "$positive" "$work/swift-uikit.files"
unchanged "$negative" "$work/inert.files"
[[ $(sha256 "$rust") == "$rust_hash" && $(sha256 "$swift") == "$swift_hash" ]] || exit 1
phase="temporary directory cleanup"
