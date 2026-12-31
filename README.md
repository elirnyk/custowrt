# Custom OpenWrt image (ASU) + GitHub Releases

This repo builds a custom OpenWrt image using the public [ASU sysupgrade server](https://sysupgrade.openwrt.org/) and publishes the built image as a **GitHub Release asset** (not GitHub Pages).

The build is driven by `./bld_openwrt.sh`, which preserves the original script’s behavior: it submits the same ASU request (same target/profile/packages/defaults), polls until the build completes, downloads the image, and verifies the SHA256 reported by ASU.

## What this image is

Configuration is explicit and versioned in this repo:

- `config/build.env` — OpenWrt version, target/profile/filesystem, stable asset name
- `config/packages.txt` — package list sent to ASU
- `defaults/uci-defaults.sh` — embedded defaults script (applied by ImageBuilder/ASU as `defaults`)

Current defaults (from config):

- OpenWrt: `25.12.7`
- Target/profile: `x86/64` / `generic`
- Filesystem: `ext4` (combined image)

Built-in behavior (from `defaults/uci-defaults.sh`):

- Installs a preinit script to persistently rename NICs based on PCI slot or MAC (`/etc/persistent-interfaces`)
- Sets LAN IP to `192.168.192.1`
- Configures `wan` (DHCP on `eth1`) and `mgmt` (DHCP on `eth127`) plus a `mgmt` firewall zone
- Adds a public SSH key to `/etc/dropbear/authorized_keys` (public config only; **no private keys**)

## Build locally

Requirements: `bash`, `curl`, `jq`.

```sh
./bld_openwrt.sh            # uses version from config/build.env
./bld_openwrt.sh 25.12.7    # explicit version
```

Outputs are written to `download/<request_hash>/` and include:

- the original ASU image (`*.img.gz`)
- a stable-named copy (`openwrt-warsha-router-x86-64-generic-ext4-combined.img.gz` by default)
- `sha256sums.txt`
- `build-manifest.json` (version, target/profile, request hash, image name, SHA256, size, package list)

The script fails if the downloaded image SHA256 does not match the ASU-reported SHA256. Polling logs include `status`, `detail`, `queue_position`, and `enqueued_at`.

ASU's public build store is short-lived (typically a few hours; historically 24h, later reduced to ~3h), so download promptly and keep your own copy. If a cached build returns `status=200` but its store files have expired, the script reports a download failure; wait for the ASU job TTL to expire or change config to force a new build.

## GitHub Actions build / release

Workflow: `.github/workflows/build-openwrt.yml`

Triggers:

- **Manual**: `workflow_dispatch` with an optional `version` input (defaults to `config/build.env`)
- **Push** to `main`/`master` for relevant paths (`bld_openwrt.sh`, `config/**`, `defaults/**`, workflow)
- **Scheduled**: optional daily cron that performs a *version-check/build-if-needed* (skips if a release for the configured version already exists). Cron timing is not relied upon.
- **Pull requests**: build-only validation may run for same-repo PRs; it **does not publish** and requires no secrets. Fork PRs are skipped for the build job.

Publishing:

- Build job permissions: `contents: read`
- Release job permissions: `contents: write` (only for trusted non-PR runs)
- Publishes a GitHub Release tagged like `openwrt-<version>-<request-hash-prefix>`
- Uploads assets: original image, `sha256sums.txt`, `build-manifest.json`, and the stable-named image copy
- Release creation/upload is idempotent (existing releases are updated with `--clobber`)
- The build step retries transient ASU queue/store timeouts up to 3 times (each polling window is ~30 min by default; job timeout is 180 min) and logs the ASU `queue_position` on every poll

No secrets are required beyond the default `GITHUB_TOKEN`. Releases in a public repo are anonymously downloadable.

## Download the latest image

- Releases page: `https://github.com/<owner>/<repo>/releases/latest`
- Stable asset name (example): `openwrt-warsha-router-x86-64-generic-ext4-combined.img.gz`
- Checksums: `sha256sums.txt`
- Metadata: `build-manifest.json`

Verify after download:

```sh
sha256sum -c sha256sums.txt
```

## What to edit

- Change OpenWrt version / target / stable name: `config/build.env`
- Change packages: `config/packages.txt` (one per line; `#` comments allowed)
- Change embedded defaults: `defaults/uci-defaults.sh` (keep it as a shell script; it is JSON-encoded by the build script)

## Notes / safety

- The ASU build store is not a long-term archive; the workflow downloads the image immediately and publishes it to GitHub Releases.
- Downloaded images/build outputs are ignored by git (`.gitignore`).
- Do not add secrets (private keys, passwords, tokens) to this repo. The SSH key in defaults is intentionally public. 
