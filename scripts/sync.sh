#!/usr/bin/env bash
# Build the signed APT index ("trixie main", amd64/arm64/all) for the Skew mirror.
#
# All .deb packages live in ONE public repository, skewlinux/packages: one GitHub
# release per package version, tagged <package>-<version>. This script never
# stores .debs. Each Packages entry points at pool/<tag>/<file>, which vercel.json
# redirects to that release asset. APT verifies hashes from the signed Release
# file, so the redirect does not need to be trusted.
#
# Usage:
#   scripts/sync.sh                 list releases of skewlinux/packages (gh, GH_TOKEN)
#   scripts/sync.sh --offline DIR   index DIR/<tag>/*.deb instead (tests)
#   scripts/sync.sh --out DIR       write indexes to DIR (default: public/)
#   scripts/sync.sh --cache DIR     .deb download cache (default: .cache/)
#
# Environment:
#   SKEW_APT_SIGNING_KEY        ASCII-armored private key without passphrase.
#                               Unset: indexes are published unsigned (warned).
#   SKEW_REQUIRE_SIGNATURE=1    Fail instead of publishing unsigned indexes (CI).
#   SKEW_PACKAGES_REPO          Override the package repo (default skewlinux/packages).
#   GH_TOKEN                    Token used by gh in online mode.
set -euo pipefail

SUITE=trixie
COMPONENT=main
ARCHES=(amd64 arm64 all)
PACKAGES_REPO=${SKEW_PACKAGES_REPO:-skewlinux/packages}
MAX_RELEASE_PAGES=50
DOWNLOAD_ATTEMPTS=4

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
VERCEL_FILE=$ROOT/vercel.json
OUT=$ROOT/public
CACHE_DIR=$ROOT/.cache
OFFLINE_DIR=
MANIFEST=
WORK=
GNUPG_TMP=

log() { printf '[sync] %s\n' "$*" >&2; }
warn() { printf '[sync] WARNING: %s\n' "$*" >&2; }
die() { printf '[sync] ERROR: %s\n' "$*" >&2; exit 1; }

cleanup() {
    if [[ -n $GNUPG_TMP ]]; then
        gpgconf --homedir "$GNUPG_TMP" --kill gpg-agent >/dev/null 2>&1 || true
        rm -rf -- "$GNUPG_TMP"
    fi
    if [[ -n $WORK ]]; then
        rm -rf -- "$WORK"
    fi
}
trap cleanup EXIT

valid_tag() { [[ $1 =~ ^[A-Za-z0-9_][A-Za-z0-9_.+-]*$ ]]; }
valid_deb_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9_.+~-]*\.deb$ ]]; }

parse_args() {
    while (($# > 0)); do
        case $1 in
            --offline) OFFLINE_DIR=${2:?--offline needs a directory}; shift 2 ;;
            --out) OUT=${2:?--out needs a directory}; shift 2 ;;
            --cache) CACHE_DIR=${2:?--cache needs a directory}; shift 2 ;;
            -h|--help) sed -n '2,19p' "${BASH_SOURCE[0]}"; exit 0 ;;
            *) die "unknown argument: $1" ;;
        esac
    done
    if [[ -n $OFFLINE_DIR ]]; then
        [[ -d $OFFLINE_DIR ]] || die "not a directory: $OFFLINE_DIR"
        OFFLINE_DIR=$(cd "$OFFLINE_DIR" && pwd)
    fi
    mkdir -p -- "$OUT" "$CACHE_DIR"
    OUT=$(cd "$OUT" && pwd)
    CACHE_DIR=$(cd "$CACHE_DIR" && pwd)
}

check_tools() {
    local tool
    for tool in jq dpkg-deb dpkg-scanpackages apt-ftparchive gzip diff; do
        command -v "$tool" >/dev/null || die "missing tool: $tool (apt-get install dpkg-dev apt-utils jq)"
    done
    if [[ -z $OFFLINE_DIR ]]; then
        command -v gh >/dev/null || die "gh is required in online mode"
    fi
    if [[ -n ${SKEW_APT_SIGNING_KEY:-} ]]; then
        command -v gpg >/dev/null || die "gpg is required to sign the indexes (apt-get install gnupg)"
    fi
}

# vercel.json must have exactly the one rule that maps /pool/<tag>/<file> to the
# packages repo. Refuse to run if it is missing or points anywhere else.
require_redirect() {
    local src="/pool/:tag/:file"
    local dst="https://github.com/skewlinux/packages/releases/download/:tag/:file"
    jq -e --arg s "$src" --arg d "$dst" \
        '[.redirects[]? | select(.source == $s and .destination == $d and .permanent == false)] | length == 1' \
        "$VERCEL_FILE" >/dev/null \
        || die "vercel.json must contain exactly one redirect $src -> $dst (permanent: false)"
    jq -e '[.redirects[]?.destination | select(test("github.com/skewlinux/packages/") | not)] | length == 0' \
        "$VERCEL_FILE" >/dev/null \
        || die "vercel.json has a redirect to a repo other than skewlinux/packages"
}

# Paginate the releases endpoint by hand, appending one JSON object per non-draft
# release to $2. Returns 1 if the repo does not exist or is not visible; dies on
# any other failure so a transient error cannot publish a partial index.
fetch_releases() {
    local repo=$1 outfile=$2 page=1 body count err
    err=$WORK/gh-stderr
    : > "$outfile"
    while ((page <= MAX_RELEASE_PAGES)); do
        if ! body=$(gh api "repos/$repo/releases?per_page=100&page=$page" 2>"$err" </dev/null); then
            if grep -q 'HTTP 404' "$err"; then
                return 1
            fi
            cat "$err" >&2
            die "listing releases of $repo failed"
        fi
        count=$(jq 'length' <<<"$body")
        jq -c '.[] | select(.draft != true)' <<<"$body" >> "$outfile"
        if ((count < 100)); then
            return 0
        fi
        page=$((page + 1))
    done
    die "$repo has more than $MAX_RELEASE_PAGES pages of releases"
}

download_asset() { # api_url dest
    local url=$1 dest=$2 path attempt tmp
    path=${url#https://api.github.com/}
    tmp=$dest.part
    for ((attempt = 1; attempt <= DOWNLOAD_ATTEMPTS; attempt++)); do
        if gh api -H 'Accept: application/octet-stream' "$path" >"$tmp" </dev/null; then
            mv -f -- "$tmp" "$dest"
            return 0
        fi
        warn "download attempt $attempt failed: $dest"
        sleep $((attempt * 5))
    done
    rm -f -- "$tmp"
    die "giving up downloading $dest"
}

collect_online() {
    local releases=$WORK/releases.ndjson assets epoch tag file size url dest_dir dest
    if ! fetch_releases "$PACKAGES_REPO" "$releases"; then
        warn "$PACKAGES_REPO not found or not visible; publishing an empty index"
        return 0
    fi
    if [[ ! -s $releases ]]; then
        warn "$PACKAGES_REPO has no published releases; publishing an empty index"
        return 0
    fi

    assets=$WORK/assets.tsv
    jq -r '
        select(.tag_name != null) as $r
        | (($r.published_at // $r.created_at) | fromdateiso8601) as $epoch
        | $r.assets[]? | select(.name | endswith(".deb"))
        | [$epoch, $r.tag_name, .name, (.size | tostring), .url] | @tsv' "$releases" > "$assets"

    while IFS=$'\t' read -r epoch tag file size url; do
        if ! valid_tag "$tag" || ! valid_deb_name "$file"; then
            warn "skipping asset with unsafe name: $tag/$file"
            continue
        fi
        case $url in
            https://api.github.com/repos/*) ;;
            *) die "unexpected asset URL for $tag/$file" ;;
        esac
        dest_dir=$CACHE_DIR/$tag
        dest=$dest_dir/$file
        mkdir -p -- "$dest_dir"
        if [[ -f $dest && $(stat -c %s -- "$dest") == "$size" ]]; then
            log "cached   $tag/$file"
        else
            log "download $tag/$file"
            download_asset "$url" "$dest"
        fi
        printf '%s\t%s\t%s\t%s\n' "$epoch" "$tag" "$file" "$dest" >> "$MANIFEST"
    done < "$assets"
}

# Offline layout: DIR/<tag>/*.deb. A release's age is its tag directory's mtime,
# which online mode takes from published_at.
collect_offline() {
    local tag_dir deb tag file epoch
    shopt -s nullglob
    for tag_dir in "$OFFLINE_DIR"/*/; do
        tag=$(basename -- "$tag_dir")
        valid_tag "$tag" || die "bad tag directory name: $tag"
        epoch=$(stat -c %Y -- "$tag_dir")
        for deb in "$tag_dir"*.deb; do
            file=$(basename -- "$deb")
            valid_deb_name "$file" || die "bad .deb file name: $deb"
            printf '%s\t%s\t%s\t%s\n' "$epoch" "$tag" "$file" "$(cd "$tag_dir" && pwd)/$file" >> "$MANIFEST"
        done
    done
    shopt -u nullglob
}

# Keep every version, but only one copy of each package+version+architecture: the
# copy from the newest release. Stage the pool layout, then generate the
# per-architecture indexes and the Release file.
build_indexes() {
    local stage=$WORK/stage dists=$WORK/dists/$SUITE
    local epoch tag file path meta pkg ver arch key arch_dir kept=0 candidates
    local -A seen=()

    mkdir -p -- "$stage/pool" "$dists/$COMPONENT"
    sort -t $'\t' -k1,1nr "$MANIFEST" > "$WORK/manifest.sorted"
    candidates=$(wc -l < "$WORK/manifest.sorted")
    log "considering $candidates .deb file(s)"

    while IFS=$'\t' read -r epoch tag file path; do
        # shellcheck disable=SC2016  # dpkg-deb's ${Field} placeholders, not shell expansion
        meta=$(dpkg-deb -W --showformat='${Package}\t${Version}\t${Architecture}' -- "$path") \
            || die "not a readable .deb: $path"
        IFS=$'\t' read -r pkg ver arch <<<"$meta"
        key="$pkg $ver $arch"
        if [[ -n ${seen[$key]:-} ]]; then
            warn "duplicate $key in $tag/$file; keeping the copy from the newest release"
            continue
        fi
        seen[$key]=1
        mkdir -p -- "$stage/pool/$tag"
        cp -- "$path" "$stage/pool/$tag/$file"
        kept=$((kept + 1))
    done < "$WORK/manifest.sorted"
    log "indexing $kept package file(s)"
    KEPT=$kept

    for arch in "${ARCHES[@]}"; do
        arch_dir=$dists/$COMPONENT/binary-$arch
        mkdir -p -- "$arch_dir"
        if ! (cd "$stage" && dpkg-scanpackages -m --arch "$arch" pool /dev/null) \
            > "$arch_dir/Packages" 2>"$WORK/scan.err"; then
            cat "$WORK/scan.err" >&2
            die "dpkg-scanpackages failed for $arch"
        fi
        gzip -9 -n -c -- "$arch_dir/Packages" > "$arch_dir/Packages.gz"
    done

    cat > "$WORK/apt-ftparchive.conf" <<CONF
APT::FTPArchive::Release {
  Origin "Skew Linux";
  Label "Skew Linux";
  Suite "$SUITE";
  Codename "$SUITE";
  Architectures "${ARCHES[*]}";
  Components "$COMPONENT";
  Description "Skew Linux package archive";
};
CONF
    # Written outside $dists so apt-ftparchive never hashes a partial Release.
    (cd "$dists" && apt-ftparchive -c "$WORK/apt-ftparchive.conf" release .) > "$WORK/Release" \
        || die "apt-ftparchive release failed"
    # apt-ftparchive omits Acquire-By-Hash when false; state it explicitly.
    # Added before any hashing, and the Release file itself is never hashed.
    sed -i '/^Date:/a Acquire-By-Hash: no' "$WORK/Release"
    mv -- "$WORK/Release" "$dists/Release"
}

# True when the freshly built Release (minus its Date line, which changes on
# every run) matches the published one and the signing state agrees.
same_as_published() {
    local live=$OUT/dists/$SUITE new=$WORK/dists/$SUITE
    [[ -f $live/Release ]] || return 1
    diff -q <(grep -v '^Date:' "$live/Release") <(grep -v '^Date:' "$new/Release") >/dev/null || return 1
    if [[ -n ${SKEW_APT_SIGNING_KEY:-} && ! -f $live/InRelease ]]; then
        return 1
    fi
    return 0
}

sign_release() {
    local dists=$WORK/dists/$SUITE
    if [[ -z ${SKEW_APT_SIGNING_KEY:-} ]]; then
        [[ -z ${SKEW_REQUIRE_SIGNATURE:-} ]] \
            || die "SKEW_REQUIRE_SIGNATURE is set but SKEW_APT_SIGNING_KEY is empty"
        warn "SKEW_APT_SIGNING_KEY is not set: publishing UNSIGNED indexes."
        warn "apt will reject these. This is for local testing only."
        return 0
    fi
    GNUPG_TMP=$(mktemp -d)
    chmod 700 "$GNUPG_TMP"
    printf '%s\n' "$SKEW_APT_SIGNING_KEY" \
        | gpg --homedir "$GNUPG_TMP" --batch --quiet --import \
        || die "could not import SKEW_APT_SIGNING_KEY (ASCII-armored private key, no passphrase)"
    gpg --homedir "$GNUPG_TMP" --batch --yes --digest-algo SHA256 \
        --clearsign --output "$dists/InRelease" "$dists/Release" \
        || die "clearsigning InRelease failed"
    gpg --homedir "$GNUPG_TMP" --batch --yes --armor --digest-algo SHA256 \
        --detach-sign --output "$dists/Release.gpg" "$dists/Release" \
        || die "signing Release.gpg failed"
    gpg --homedir "$GNUPG_TMP" --batch --verify "$dists/Release.gpg" "$dists/Release" 2>/dev/null \
        || die "self-check of Release.gpg failed"
    log "signed Release (InRelease, Release.gpg)"
}

publish() {
    local live=$OUT/dists/$SUITE
    mkdir -p -- "$OUT/dists"
    if [[ -e $live ]]; then
        mv -- "$live" "$WORK/previous"
    fi
    mv -- "$WORK/dists/$SUITE" "$live"
    log "published $live"
}

main() {
    parse_args "$@"
    check_tools
    require_redirect
    WORK=$(mktemp -d "$(dirname -- "$OUT")/.skew-sync.XXXXXX")
    MANIFEST=$WORK/manifest.tsv
    : > "$MANIFEST"

    if [[ -n $OFFLINE_DIR ]]; then
        log "offline mode: $OFFLINE_DIR"
        collect_offline
    else
        log "online mode: $PACKAGES_REPO"
        collect_online
    fi

    build_indexes
    # Before the first release, with no signing key configured yet, there is
    # nothing to publish: exit cleanly instead of failing the scheduled run
    # every six hours until v1. Anything that is published still has to be
    # signed (SKEW_REQUIRE_SIGNATURE), and with a key an empty archive is
    # published signed as before.
    if [[ $KEPT -eq 0 && -z ${SKEW_APT_SIGNING_KEY:-} && ! -f $OUT/dists/$SUITE/Release ]]; then
        log "no Skew packages released yet and no signing key; nothing published"
        return 0
    fi
    if same_as_published; then
        log "index unchanged; nothing published"
        return 0
    fi
    sign_release
    publish
}

main "$@"
