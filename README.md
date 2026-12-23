# skew-mirror

APT package index for Skew Linux (Debian 13 "trixie", component `main`, architectures
`amd64 arm64 all`). Hosted on Vercel as a static site.

## How it works

- **Indexes live here.** `scripts/sync.sh` builds `public/dists/trixie/...`
  (`Packages`, `Packages.gz`, `Release`, `InRelease`, `Release.gpg`). Vercel serves only
  `public/`.
- **Packages live on GitHub.** All `.deb` files are in `skewlinux/packages`, one GitHub
  release per package version, tagged `<package>-<version>` (e.g. `skew-compositor-1.0.1`).
  Nothing is copied here. Each `Packages` entry has `Filename: pool/<tag>/<file>`, and
  `vercel.json` redirects `/pool/:tag/:file` to
  `https://github.com/skewlinux/packages/releases/download/:tag/:file`. That is the only
  redirect, so the mirror cannot be used as an open redirect.
- **Why the redirect is safe.** APT verifies every `.deb` against the hashes in the signed
  `Release` file, so a redirect that serves the wrong bytes is rejected.
- **Versions.** Every version stays in `Packages`, so pinning and downgrades work. When the
  same package+version+arch exists in two releases, the copy from the newest release is kept.
- **Publishing a package.** The package workflow lives in `skewlinux/skew`, not here. It
  uploads `.deb` files to `skewlinux/packages` and then sends `repository_dispatch` (type
  `skew-release`) to this repo, which re-runs `sync.sh`. Skew's own releases never carry `.deb`s.
- **Never replace a published `.deb`.** Clients that already have a version's hash would
  fail with mismatches. A fix is a higher version and a new release.
- **Epochs.** Debian versions with an epoch (`1:2.0`) contain `:`, which tags cannot.
  Publishers tag as `<package>-<version>` with `:` replaced by `_`. Avoid epochs in Skew packages.
  `sync.sh` reads package and version from each `.deb`, so it does not parse tags.

## Hard requirements

- **`skewlinux/packages` must stay PUBLIC.** Anonymous `apt` downloads go through the
  redirect to GitHub. A private repo returns 404 and every install fails.
- Source repo lists are not used. Missing repo or no releases gives a warning and an empty
  but valid, signed index.

## Secrets

| Name | Where | Purpose |
| --- | --- | --- |
| `SKEW_APT_SIGNING_KEY` | this repo's Actions secrets | ASCII-armored private key, no passphrase. Required in CI (`SKEW_REQUIRE_SIGNATURE=1`). |
| `MIRROR_GH_TOKEN` | not used | Not needed: `skewlinux/packages` is public, so `github.token` reads it. |

Generate the signing key on a trusted machine. The key never goes into git:

```bash
export GNUPGHOME="$(mktemp -d)"
gpg --batch --pinentry-mode loopback --passphrase '' \
    --quick-gen-key 'Skew Linux APT archive <apt@skew.invalid>' ed25519 sign 5y
gpg --armor --export "apt@skew.invalid" > skew-archive-keyring.asc   # public: add to public/
gpg --armor --export-secret-keys "apt@skew.invalid"                  # private: paste into the secret
```

Then add `public/skew-archive-keyring.asc` in a later commit (the owner adds it) and put the
private key in the `SKEW_APT_SIGNING_KEY` secret. Delete the local `GNUPGHOME` afterwards.

Clients install the public key as `/usr/share/keyrings/skew-archive-keyring.gpg` (dearmored
with `gpg --dearmor`).

## Connecting Vercel

1. Import this repo in Vercel (Git integration, branch `main`). Framework preset: Other. No
   build command. `vercel.json` sets the output directory to `public`.
2. Add the custom domain in Vercel's project settings and point DNS at it.
3. Replace `<your-mirror-domain>` in `public/index.html` with the real domain.

## Running locally

```bash
sudo apt-get install -y dpkg-dev apt-utils gnupg jq shellcheck
shellcheck scripts/sync.sh tests/offline-test.sh
bash tests/offline-test.sh          # offline: fixtures, throwaway key, apt end-to-end
GH_TOKEN=... scripts/sync.sh        # online: lists skewlinux/packages (unsigned without a key)
```

`scripts/sync.sh --offline DIR` indexes `DIR/<tag>/*.deb`. Tests use this layout.

## Known limits / not yet verified

- Verified offline: index generation, signatures, hash checks, apt `update`/`download`
  against a local server (`tests/offline-test.sh`).
- Not verified here: the Vercel redirect and apt following a redirect to GitHub's asset
  storage on Debian 13. This must be checked before v1.
- Not verified here: the online path against the real GitHub API, and the missing-repo warning.
- Cached `.deb`s in `.cache/` are never pruned. They are not committed.
