#!/usr/bin/env bash
# Smoke-test a built release IN the Termux aarch64 container (bionic, Android's userland): unzip the release zip
# after checking SHA256SUMS, then run acp-smoke.mjs against it with Termux's own node, the way an ACP client runs it.
#
#   termux/opencode-build/smoke/run-termux.sh <out-dir> [report.json]
#
# <out-dir> is build.sh's $OUT (the zip, SHA256SUMS, manifest.json). Needs a docker host that runs linux/arm64
# natively (CI: ubuntu-24.04-arm); on x86_64 it would need qemu binfmt, which this script never installs.
# Network: the container installs nodejs-lts, ripgrep and unzip from Termux's repo, and the smoke reaches
# opencode.ai for the free model list (no credentials; nothing is sent but OpenCode's own catalog requests).
set -Eeuo pipefail
usage="usage: run-termux.sh <out-dir> [report.json]"
OUT=$(readlink -f "${1:?$usage}")
REPORT=${2:-$OUT/smoke-report.json}
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=../versions.env
. "$HERE/../versions.env"
die() { printf '[smoke] FAIL: %s\n' "$*" >&2; exit 1; }

[ "$(uname -m)" = aarch64 ] || [ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ] \
  || die "this $(uname -m) host cannot run the linux/arm64 Termux image (needs an arm64 host)"
[ -f "$OUT/SHA256SUMS" ] || die "$OUT has no SHA256SUMS"
zip=$(awk 'NR==1 {print $2}' "$OUT/SHA256SUMS"); zip=${zip#\*}
[[ $zip =~ ^opencode2-[0-9A-Za-z.+-]+-android-aarch64\.zip$ ]] && [ -f "$OUT/$zip" ] || die "SHA256SUMS names no release zip here"
(cd "$OUT" && sha256sum -c --strict SHA256SUMS) || die "SHA256SUMS does not match"
version=$(sed -n 's/^opencode2-\(.*\)-android-aarch64\.zip$/\1/p' <<<"$zip")

box=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/oc-smoke.XXXXXX")
mkdir -p "$box/in" "$box/out"
cp "$OUT/$zip" "$box/in/"; cp "$HERE/acp-smoke.mjs" "$box/in/"
chmod -R a+rX "$box/in"; chmod 0777 "$box/out"   # the container's user is uid 1000

# Inside: Termux packages, the zip unpacked by Termux's own unzip into the user's home, then the smoke.
inner='set -euo pipefail
: "${PREFIX:=/data/data/com.termux/files/usr}"; export TMPDIR="$PREFIX/tmp"; mkdir -p "$TMPDIR"   # Termux: /tmp is not writable for the user
apt-get update -q >/dev/null || apt-get update
# the image is older than the repo: upgrade first, or new packages link against libraries it lacks (libcrypto.so.4)
apt-get -y -q -o Dpkg::Options::=--force-confnew dist-upgrade >"$TMPDIR/apt.log" 2>&1 || { tail -20 "$TMPDIR/apt.log"; exit 1; }
apt-get install -y -q -o Dpkg::Options::=--force-confnew nodejs-lts ripgrep unzip >>"$TMPDIR/apt.log" 2>&1 || { tail -20 "$TMPDIR/apt.log"; exit 1; }
node --version >/dev/null || { tail -20 "$TMPDIR/apt.log"; echo "[smoke] node does not start"; exit 1; }
echo "[smoke] termux: node $(node --version), $(rg --version | head -1), android api $(getprop ro.build.version.sdk 2>/dev/null || echo ?)"
rel=$HOME/oc-release; mkdir -p "$rel"; unzip -q -o "/in/$ZIP" -d "$rel"
node /in/acp-smoke.mjs "$rel" --out /out/report.json --expect-version "$VERSION"'

echo "[smoke] $zip in $TERMUX_IMAGE"
rc=0
docker run --rm --privileged --platform linux/arm64 --name "oc-smoke-$$" --tmpfs /tmp:mode=0771,uid=2000,gid=2000 \
  -v "$box/in:/in:ro" -v "$box/out:/out" "$TERMUX_IMAGE" \
  env ZIP="$zip" VERSION="$version" bash -c "$inner" || rc=$?
[ -f "$box/out/report.json" ] && cp "$box/out/report.json" "$REPORT" && echo "[smoke] report: $REPORT"
exit "$rc"
