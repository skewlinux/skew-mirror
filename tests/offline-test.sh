#!/usr/bin/env bash
# Offline test for scripts/sync.sh. Fixtures, a throwaway GPG key and all output
# live in one mktemp directory that is removed on exit. Nothing is committed.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SYNC=$ROOT/scripts/sync.sh
TMP=$(mktemp -d "${TMPDIR:-/tmp}/skew-mirror-test.XXXXXX")
export GNUPGHOME=$TMP/gnupg
PASS=0
FAIL=0
SERVER_PID=

cleanup() {
    if [[ -n $SERVER_PID ]]; then
        kill "$SERVER_PID" 2>/dev/null || true
    fi
    gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    rm -rf -- "$TMP"
}
trap cleanup EXIT

report() { # description, exit status
    if [[ $2 == 0 ]]; then
        echo "PASS: $1"
        PASS=$((PASS + 1))
    else
        echo "FAIL: $1"
        FAIL=$((FAIL + 1))
    fi
}

check() { # description, command...
    local desc=$1
    shift
    if "$@"; then report "$desc" 0; else report "$desc" 1; fi
}

make_deb() { # dir package version arch
    local dir=$1 pkg=$2 ver=$3 arch=$4 build
    build=$(mktemp -d "$TMP/build.XXXXXX")
    mkdir -p "$build/pkg/DEBIAN" "$build/pkg/usr/share/doc/$pkg"
    cat > "$build/pkg/DEBIAN/control" <<CTRL
Package: $pkg
Version: $ver
Architecture: $arch
Maintainer: Skew Test <skew-test@example.invalid>
Description: throwaway test package $pkg
CTRL
    echo "fixture $pkg $ver $arch" > "$build/pkg/usr/share/doc/$pkg/README"
    mkdir -p -- "$dir"
    dpkg-deb --root-owner-group --build "$build/pkg" "$dir/${pkg}_${ver}_${arch}.deb" >/dev/null
}

verify_hashes() { # dists dir: every SHA256 line of Release must match its file
    local dir=$1 count
    awk '/^SHA256:/ {f = 1; next} /^[A-Za-z]/ {f = 0} f && NF == 3 {print $1 "  " $3}' \
        "$dir/Release" > "$TMP/sha256.txt"
    count=$(wc -l < "$TMP/sha256.txt")
    ((count >= 6)) && (cd "$dir" && sha256sum -c --quiet "$TMP/sha256.txt")
}

# ---- fixtures: DIR/<tag>/*.deb, tag = <package>-<version> ----------------------
FIX=$TMP/fixtures
make_deb "$FIX/skew-tools-1.0.0" skew-tools 1.0.0 amd64
make_deb "$FIX/skew-tools-1.1.0" skew-tools 1.1.0 amd64
make_deb "$FIX/skew-data-1.0.0" skew-data 1.0.0 all
make_deb "$FIX/skew-code-cli-0.1.0" skew-code-cli 0.1.0 arm64
# Same package+version+arch published in two releases: only the newest copy is kept.
make_deb "$FIX/skew-dup-2.0-old" skew-dup 2.0 amd64
make_deb "$FIX/skew-dup-2.0" skew-dup 2.0 amd64
# Release age comes from the tag directory mtime in offline mode.
touch -d '2026-01-01T00:00:00Z' "$FIX/skew-tools-1.0.0" "$FIX/skew-data-1.0.0" "$FIX/skew-dup-2.0-old"
touch -d '2026-02-01T00:00:00Z' "$FIX/skew-tools-1.1.0" "$FIX/skew-dup-2.0"
touch -d '2026-01-15T00:00:00Z' "$FIX/skew-code-cli-0.1.0"

EMPTY=$TMP/empty-fixtures
mkdir -p "$EMPTY"

# ---- throwaway signing key ----------------------------------------------------
mkdir -m 700 -- "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase '' \
    --quick-gen-key 'Skew Mirror Test <skew-mirror-test@example.invalid>' ed25519 sign 1d \
    >/dev/null 2>&1
gpg --batch --armor --export-secret-keys > "$TMP/secret.asc"
gpg --batch --export > "$TMP/pub.gpg"

# ---- run the sync ---------------------------------------------------------------
OUT=$TMP/out
D=$OUT/dists/trixie
CACHE=$TMP/cache
run_sync() { # source dir, output dir
    SKEW_APT_SIGNING_KEY=$(cat "$TMP/secret.asc") \
        "$SYNC" --offline "$1" --out "$2" --cache "$CACHE" 2>"$TMP/sync.log"
}

if ! run_sync "$FIX" "$OUT"; then
    echo "sync.sh failed on the fixtures:"
    cat "$TMP/sync.log"
    exit 1
fi

check "Release, InRelease and Release.gpg written" \
    test -f "$D/Release" -a -f "$D/InRelease" -a -f "$D/Release.gpg"
check "Packages and Packages.gz written for amd64, arm64, all" \
    test -f "$D/main/binary-amd64/Packages" -a -f "$D/main/binary-amd64/Packages.gz" \
    -a -f "$D/main/binary-arm64/Packages" -a -f "$D/main/binary-arm64/Packages.gz" \
    -a -f "$D/main/binary-all/Packages" -a -f "$D/main/binary-all/Packages.gz"
check "two versions of skew-tools both listed (pinning/downgrades), pool/<tag>/ paths" \
    bash -c "grep -qxF 'Filename: pool/skew-tools-1.0.0/skew-tools_1.0.0_amd64.deb' '$D/main/binary-amd64/Packages' \
        && grep -qxF 'Filename: pool/skew-tools-1.1.0/skew-tools_1.1.0_amd64.deb' '$D/main/binary-amd64/Packages' \
        && [[ \$(grep -c '^Package: skew-tools\$' '$D/main/binary-amd64/Packages') == 2 ]]"
check "skew-dup present once, from the newest release" \
    bash -c "[[ \$(grep -c '^Package: skew-dup\$' '$D/main/binary-amd64/Packages') == 1 ]] \
        && grep -qxF 'Filename: pool/skew-dup-2.0/skew-dup_2.0_amd64.deb' '$D/main/binary-amd64/Packages'"
check "arm64 lists skew-code-cli under its tag" \
    grep -qxF 'Filename: pool/skew-code-cli-0.1.0/skew-code-cli_0.1.0_arm64.deb' "$D/main/binary-arm64/Packages"
check "arm64 index has no amd64-only packages" \
    bash -c "! grep -q '^Package: skew-tools\$' '$D/main/binary-arm64/Packages'"
check "binary-all holds only Architecture: all packages" \
    bash -c "grep -qxF 'Package: skew-data' '$D/main/binary-all/Packages' \
        && ! grep -q '^Architecture: amd64' '$D/main/binary-all/Packages'"
check "all-arch package is also in the amd64 index" \
    grep -qxF 'Package: skew-data' "$D/main/binary-amd64/Packages"
check "Packages.gz decompresses to Packages" \
    bash -c "for a in amd64 arm64 all; do gzip -dc '$D/main/binary-'\$a/Packages.gz | cmp -s - '$D/main/binary-'\$a/Packages || exit 1; done"
check "Release SHA256 entries match the files" verify_hashes "$D"
check "Release fields: Suite, Codename, Architectures, Components, Acquire-By-Hash" \
    bash -c "grep -qxF 'Suite: trixie' '$D/Release' && grep -qxF 'Codename: trixie' '$D/Release' \
        && grep -qxF 'Architectures: amd64 arm64 all' '$D/Release' \
        && grep -qxF 'Components: main' '$D/Release' && grep -qxF 'Acquire-By-Hash: no' '$D/Release'"
check "InRelease verifies with the throwaway public key" \
    gpgv --keyring "$TMP/pub.gpg" "$D/InRelease"
check "Release.gpg verifies with the throwaway public key" \
    gpgv --keyring "$TMP/pub.gpg" "$D/Release.gpg" "$D/Release"

# Second run with identical input must not republish.
if run_sync "$FIX" "$OUT"; then
    check "re-run with unchanged input reports 'unchanged'" grep -q 'index unchanged' "$TMP/sync.log"
else
    report "re-run with unchanged input" 1
fi

# Empty package set still yields a valid, signed index (repo missing or no releases yet).
if run_sync "$EMPTY" "$TMP/empty-out"; then
    check "empty source produces a signed, valid empty index" \
        bash -c "[[ ! -s '$TMP/empty-out/dists/trixie/main/binary-amd64/Packages' ]] \
            && gpgv --keyring '$TMP/pub.gpg' '$TMP/empty-out/dists/trixie/InRelease'"
else
    report "empty source produces a signed, valid empty index" 1
fi

# Unsigned run: warns loudly and writes no signatures.
if env -u SKEW_APT_SIGNING_KEY "$SYNC" --offline "$FIX" --out "$TMP/unsigned" --cache "$CACHE" 2>"$TMP/unsigned.log"; then
    check "unsigned run warns that indexes are UNSIGNED" grep -q 'UNSIGNED' "$TMP/unsigned.log"
    check "unsigned run writes no InRelease" test ! -e "$TMP/unsigned/dists/trixie/InRelease"
else
    report "unsigned run completes" 1
fi

# CI mode refuses to publish unsigned indexes.
if env -u SKEW_APT_SIGNING_KEY SKEW_REQUIRE_SIGNATURE=1 "$SYNC" --offline "$FIX" --out "$TMP/required" --cache "$CACHE" 2>/dev/null; then
    report "SKEW_REQUIRE_SIGNATURE refuses unsigned publish" 1
else
    check "SKEW_REQUIRE_SIGNATURE refuses unsigned publish" test ! -e "$TMP/required/dists/trixie"
fi

# Before the first release, without a key: CI mode exits cleanly and writes nothing.
EMPTY=$TMP/empty-src
mkdir -p "$EMPTY"
if env -u SKEW_APT_SIGNING_KEY SKEW_REQUIRE_SIGNATURE=1 "$SYNC" --offline "$EMPTY" --out "$TMP/prerelease" --cache "$CACHE" 2>/dev/null; then
    check "no packages and no key: nothing published" test ! -e "$TMP/prerelease/dists/trixie"
else
    report "no packages and no key: exits cleanly" 1
fi

# A vercel.json whose pool redirect points at another repo must be refused.
BAD=$TMP/bad-repo
mkdir -p "$BAD"
cp -r "$ROOT/scripts" "$BAD/"
sed 's#skewlinux/packages/releases#skewlinux/skew/releases#' "$ROOT/vercel.json" > "$BAD/vercel.json"
if "$BAD/scripts/sync.sh" --offline "$FIX" --out "$TMP/bad-out" --cache "$CACHE" 2>/dev/null; then
    report "redirect to a repo other than skewlinux/packages is refused" 1
else
    check "redirect to a repo other than skewlinux/packages is refused, nothing published" \
        test ! -e "$TMP/bad-out/dists"
fi
check "vercel.json is valid JSON" bash -c "python3 -m json.tool '$ROOT/vercel.json' >/dev/null"

# ---- end-to-end apt check against a local HTTP server ---------------------------
# Serves the signed indexes plus the .debs at their pool paths (no redirect).
# Uses a throwaway apt configuration; the host's apt sources are not touched.
if command -v apt-get >/dev/null && command -v curl >/dev/null; then
    SITE=$TMP/site
    PORT=$((20000 + RANDOM % 20000))
    mkdir -p "$SITE/pool"
    cp -r "$FIX"/. "$SITE/pool/"
    cp -r "$OUT/dists" "$SITE/"
    python3 -m http.server --bind 127.0.0.1 --directory "$SITE" "$PORT" >"$TMP/http.log" 2>&1 &
    SERVER_PID=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        curl -fsS -o /dev/null "http://127.0.0.1:$PORT/dists/trixie/Release" 2>/dev/null && break
        sleep 0.5
    done

    APT=$TMP/apt
    mkdir -p "$APT/state/lists/partial" "$APT/cache/archives/partial" "$APT/etc" "$TMP/dl"
    cat > "$APT/apt.conf" <<CONF
Dir::State "$APT/state";
Dir::State::status "/var/lib/dpkg/status";
Dir::Cache "$APT/cache";
Dir::Etc "$APT/etc";
Dir::Etc::sourcelist "$APT/sources.list";
Dir::Etc::sourceparts "-";
APT::Architecture "amd64";
APT::Sandbox::User "root";
Acquire::Languages "none";
Debug::NoLocking "true";
CONF
    echo "deb [signed-by=$TMP/pub.gpg arch=amd64,all] http://127.0.0.1:$PORT/ trixie main" > "$APT/sources.list"
    APT_CMD=(apt-get -c "$APT/apt.conf")

    if "${APT_CMD[@]}" update >"$TMP/apt-update.log" 2>&1; then
        report "apt-get update accepts the signed mirror" 0
        (cd "$TMP/dl" && "${APT_CMD[@]}" download skew-tools >"$TMP/apt-dl.log" 2>&1) || true
        check "apt-get download picks newest skew-tools (1.1.0)" \
            test -f "$TMP/dl/skew-tools_1.1.0_amd64.deb"
        check "downloaded .deb is intact" dpkg-deb -f "$TMP/dl/skew-tools_1.1.0_amd64.deb" Version
        mkdir -p "$TMP/dl-old"
        check "apt can pin an older version (downgrade path)" \
            bash -c "cd '$TMP/dl-old' && ${APT_CMD[*]} download skew-tools=1.0.0 >/dev/null 2>&1 && test -f skew-tools_1.0.0_amd64.deb"
        # Corrupt the served .deb: apt must refuse it because the index hash differs.
        echo tamper >> "$SITE/pool/skew-tools-1.1.0/skew-tools_1.1.0_amd64.deb"
        mkdir -p "$TMP/dl2"
        if (cd "$TMP/dl2" && "${APT_CMD[@]}" download skew-tools=1.1.0 >/dev/null 2>&1); then
            report "apt rejects a .deb whose hash does not match the index" 1
        else
            report "apt rejects a .deb whose hash does not match the index" 0
        fi
    else
        echo "apt-get update output:"
        cat "$TMP/apt-update.log"
        report "apt-get update accepts the signed mirror" 1
    fi
else
    echo "SKIP: apt end-to-end check (apt-get or curl missing)"
fi

echo
echo "Results: $PASS passed, $FAIL failed"
((FAIL == 0))
