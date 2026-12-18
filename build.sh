#!/usr/bin/env bash
# Build OpenCode for Android/Termux (aarch64, bionic) from upstream source, packaged like guysoft/opencode-termux's
# opencode2 releases: opencode2-<version>-android-aarch64.zip holding opencode2 (wrapper), opencode2.bin
# [and libopentui.so], plus LICENSE (OpenCode's) and NOTICE; next to it SHA256SUMS and manifest.json.
#
#   ./build.sh            (env below; all optional)
#
# How: upstream's CLI is a `bun build --compile` executable. Bun ships an official bun-linux-aarch64-android runtime
# (NDK r27c, API 28) with the seccomp SIGSYS->ENOSYS handler Android needs, so the Android binary is a CROSS-COMPILE on
# any glibc Linux host (x86_64 or aarch64): no emulation, no NDK, no Bun build from source. patches/ adds the android
# target to upstream's packages/cli/script/build.ts (static musl opencode-pty and ripgrep embedded; @parcel/watcher,
# iroh, fff and OpenTUI's packaged libraries are glibc/musl-only and left out or never reached on Android).
# Runs as an unprivileged user, installs nothing on the host, writes only under $WORK.
#
# Env:
#   TAG=v2.6.4            upstream tag (versions.env DEFAULT_TAG)
#   SHA                   its full commit sha; required when TAG is not in versions.env KNOWN_TAGS
#   BUILD_NUMBER=1        the N of <version>-android-termux.N
#   WORK=./oc-work        work dir (upstream clone, dist, stage); OUT=$WORK/out (zip, SHA256SUMS, manifest, logs/)
#                         Bun records the absolute path of a few files under $WORK/src in the binary: the same WORK
#                         path gives a byte-identical build, and a local build carries the local path (publish CI's).
#   CACHE_DIR=$WORK/cache Bun downloads and bun's package cache (reusable across WORK dirs)
#   A previous src/, stage/ or out/ is moved aside (gio trash, else $WORK/.trash/<time>/), never deleted.
#   LIBOPENTUI            path to an Android libopentui.so to ship (optional; ACP/serve never load it)
#   RUN_AUDIT=1           `bun audit` of upstream's lockfile, recorded in logs/ and the manifest (informative)
#   RUN_URL               link to the CI run, copied into manifest.json
set -Eeuo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=versions.env
. "$HERE/versions.env"
T0=$(date +%s)
TAG=${TAG:-$DEFAULT_TAG}
SHA=${SHA:-}
BUILD_NUMBER=${BUILD_NUMBER:-1}
WORK=$(mkdir -p "${WORK:-$PWD/oc-work}" && cd "${WORK:-$PWD/oc-work}" && pwd)
OUT=${OUT:-$WORK/out}
RUN_AUDIT=${RUN_AUDIT:-1}
CACHE_DIR=$(mkdir -p "${CACHE_DIR:-$WORK/cache}" && cd "${CACHE_DIR:-$WORK/cache}" && pwd)
LOGS=$OUT/logs

say() { printf '\n[oc] %s\n' "$*"; }
die() { printf '\n[oc] FAIL: %s\n' "$*" >&2; exit 1; }
# shellcheck disable=SC2154  # rc is assigned inside the trap string
trap 'rc=$?; printf "[oc] FAIL: line %s exited %s: %s\n" "$LINENO" "$rc" "$BASH_COMMAND" >&2' ERR
sha_of() { sha256sum "$1" | cut -d' ' -f1; }
fresh_dir() {   # dir: start it empty; an old one goes to the trash, not rm -rf
  if [ -e "$1" ] && [ -n "$(ls -A "$1" 2>/dev/null)" ]; then
    if ! { command -v gio >/dev/null && gio trash "$1" 2>/dev/null; }; then
      local t; t="$WORK/.trash/$(date +%Y%m%d-%H%M%S)-$$"; mkdir -p "$t"; mv "$1" "$t/"
    fi
  fi
  mkdir -p "$1"
}
fetch() {   # url dest sha256: https only (also after a redirect), checked before it is used
  curl -fsSL --proto =https --proto-redir =https --retry 3 --max-time 900 -o "$2.part" "$1" || die "download failed: $1"
  [ "$(sha_of "$2.part")" = "$3" ] || { rm -f "$2.part"; die "sha256 mismatch: $1"; }
  mv -f "$2.part" "$2"
}

[[ $TAG =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "TAG must look like v2.6.4 (got '$TAG')"
[[ $BUILD_NUMBER =~ ^[0-9]{1,4}$ ]] || die "BUILD_NUMBER must be a number"
pinned=$(printf '%s\n' "$KNOWN_TAGS" | awk -F= -v t="$TAG" '$1 == t {print $2}')
if [ -n "$SHA" ] && [ -n "$pinned" ] && [ "$SHA" != "$pinned" ]; then die "SHA $SHA differs from the pin for $TAG ($pinned)"; fi
SHA=${SHA:-$pinned}
[[ $SHA =~ ^[0-9a-f]{40}$ ]] || die "$TAG is not pinned in versions.env KNOWN_TAGS; give its full commit sha (SHA=...)"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) HOST_ZIP=bun-linux-x64; HOST_SHA=$BUN_SHA256_LINUX_X64 ;;
  Linux-aarch64) HOST_ZIP=bun-linux-aarch64; HOST_SHA=$BUN_SHA256_LINUX_AARCH64 ;;
  *) die "build host must be glibc Linux x86_64 or aarch64 (got $(uname -s)-$(uname -m))" ;;
esac
for t in git curl unzip zip sha256sum; do command -v "$t" >/dev/null || die "missing host tool: $t"; done
fresh_dir "$OUT"; mkdir -p "$LOGS"

# --- 1. upstream source at the pinned commit ------------------------------------------------------------------
say "1/7 upstream $TAG ($SHA)"
SRC=$WORK/src
fresh_dir "$SRC"; git init -q --object-format=sha1 "$SRC"
git -C "$SRC" fetch -q --depth 1 --no-tags "$UPSTREAM_REPO" "+refs/tags/$TAG:refs/tags/$TAG" || die "cannot fetch $TAG"
got=$(git -C "$SRC" rev-parse "refs/tags/$TAG^{commit}")
[ "$got" = "$SHA" ] || die "$TAG resolves to $got, not the pinned $SHA (moved tag?)"
git -C "$SRC" -c advice.detachedHead=false checkout -q "$SHA"
VERSION_UP=$(cd "$SRC" && sed -n 's/^  "version": "\([^"]*\)",$/\1/p' package.json | head -1)
[ "v$VERSION_UP" = "$TAG" ] || die "package.json version $VERSION_UP does not match $TAG"
want_bun=$(sed -n 's/.*"packageManager": "bun@\([^"]*\)".*/\1/p' "$SRC/package.json")
[ "$want_bun" = "$BUN_VERSION" ] || die "upstream wants bun $want_bun; versions.env pins $BUN_VERSION (pin the new one)"
SOURCE_DATE_EPOCH=$(git -C "$SRC" log -1 --format=%ct)
export SOURCE_DATE_EPOCH

# --- 2. Bun: the host build tool and the Android runtime, both checked against versions.env ----------------------
say "2/7 bun $BUN_VERSION ($HOST_ZIP + bun-linux-aarch64-android)"
BUN_DIR=$CACHE_DIR/bun-$BUN_VERSION
BASE="https://github.com/oven-sh/bun/releases/download/bun-v$BUN_VERSION"
for z in "$HOST_ZIP:$HOST_SHA" "bun-linux-aarch64-android:$BUN_SHA256_ANDROID_AARCH64"; do
  name=${z%%:*} sum=${z##*:}
  if [ ! -x "$BUN_DIR/$name/bun" ]; then
    mkdir -p "$BUN_DIR"; fetch "$BASE/$name.zip" "$BUN_DIR/$name.zip" "$sum"
    unzip -oq "$BUN_DIR/$name.zip" -d "$BUN_DIR"; rm -f "$BUN_DIR/$name.zip"
  fi
done
BUN=$BUN_DIR/$HOST_ZIP/bun
ANDROID_RUNTIME=$BUN_DIR/bun-linux-aarch64-android/bun
[ "$("$BUN" --version)" = "$BUN_VERSION" ] || die "host bun is not $BUN_VERSION"
export PATH="$BUN_DIR/$HOST_ZIP:$PATH" BUN_INSTALL_CACHE_DIR=$CACHE_DIR/bun-install DO_NOT_TRACK=1 BUN_RUNTIME_TRANSPILER_CACHE_PATH=0

# --- 3. dependencies: upstream's lockfile, frozen, no lifecycle scripts --------------------------------------------
say "3/7 bun install (frozen lockfile, linux x64+arm64 natives, --ignore-scripts)"
# --os/--cpu/--libc: also fetch the linux-arm64 musl natives the android target embeds (bun.lock pins their sha512)
(cd "$SRC" && "$BUN" install --frozen-lockfile --ignore-scripts --os=linux --cpu='*' --libc='*') >"$LOGS/install.log" 2>&1 \
  || { tail -30 "$LOGS/install.log"; die "bun install failed"; }
tail -3 "$LOGS/install.log"
AUDIT='"skipped"'
if [ "$RUN_AUDIT" = 1 ]; then
  (cd "$SRC" && "$BUN" audit --json) >"$LOGS/bun-audit.json" 2>"$LOGS/bun-audit.err" || true
  (cd "$SRC" && "$BUN" audit) >"$LOGS/bun-audit.txt" 2>&1 || true
  AUDIT=$("$BUN" -e '
    const fs = require("fs"); let j = {}; try { j = JSON.parse(fs.readFileSync(process.argv[1], "utf8")) } catch { console.log(JSON.stringify("unreadable")); process.exit(0) }
    const c = {}; let n = 0
    for (const list of Object.values(j)) for (const a of Array.isArray(list) ? list : []) { c[a.severity] = (c[a.severity] || 0) + 1; n++ }
    console.log(JSON.stringify({ packages: Object.keys(j).length, advisories: n, bySeverity: c }))' "$LOGS/bun-audit.json")
  echo "[oc] bun audit (informative): $AUDIT"
fi

# --- 4. the android target ---------------------------------------------------------------------------------------
say "4/7 patch: android target"
for p in "$HERE"/patches/*.patch; do
  git -C "$SRC" apply --check "$p" || die "$(basename "$p") does not apply to $TAG"
  git -C "$SRC" apply "$p"; echo "applied $(basename "$p") ($(sha_of "$p"))"
done

# --- 5. build ----------------------------------------------------------------------------------------------------
VERSION="$VERSION_UP-android-termux.$BUILD_NUMBER"
say "5/7 build opencode $VERSION (channel $OPENCODE_CHANNEL, target linux-arm64-android)"
DIST=$WORK/dist
tb=$(date +%s)
(cd "$SRC/packages/cli" && env OPENCODE_TARGET=linux-arm64-android OPENCODE_VERSION="$VERSION" OPENCODE_CHANNEL="$OPENCODE_CHANNEL" \
   OPENCODE_BUN_RUNTIME="$ANDROID_RUNTIME" "$BUN" run script/build.ts --skip-install --skip-web-ui --outdir="$DIST") \
   >"$LOGS/build.log" 2>&1 || { tail -40 "$LOGS/build.log"; die "build.ts failed"; }
BUILD_S=$(( $(date +%s) - tb ))
BIN=$DIST/cli-linux-arm64-android/bin/opencode
[ -s "$BIN" ] || die "no binary at $BIN"

# --- 6. checks on the binary (it cannot run here unless the host is aarch64 Android) ----------------------------------
say "6/7 checks"
hdr=$(head -c 20 "$BIN" | od -An -tx1 | tr -d ' \n')
[ "${hdr:0:8}" = 7f454c46 ] && [ "${hdr:36:4}" = b700 ] || die "not an aarch64 ELF"
grep -aq -m1 '/system/bin/linker64' "$BIN" || die "no bionic interpreter (/system/bin/linker64) in the binary"
# every embedded native image, read from its ELF program headers: arch (build.ts NativeArch.verify already failed on a
# wrong one), type, PT_INTERP, and whether it is dynamic and names glibc (that one would only fail on use; README.md)
IMAGES=$("$BUN" -e '
  const { NativeArch } = await import(process.argv[2]); const fs = require("fs")
  const b = fs.readFileSync(process.argv[1]); const out = []; const all = NativeArch.images(b)
  for (const [n, i] of all.entries()) {
    const o = i.offset, end = all[n + 1]?.offset ?? b.length
    const type = { 2: "exec", 3: "dyn" }[b.readUInt16LE(o + 0x10)] ?? "other"
    const phoff = Number(b.readBigUInt64LE(o + 0x20)), phent = b.readUInt16LE(o + 0x36), phnum = b.readUInt16LE(o + 0x38)
    let interp = null, dynamic = false
    for (let k = 0; k < phnum; k++) {
      const h = o + phoff + k * phent, t = b.readUInt32LE(h)
      if (t === 2) dynamic = true
      if (t === 3) { const at = o + Number(b.readBigUInt64LE(h + 8)), len = Number(b.readBigUInt64LE(h + 32)); interp = b.toString("latin1", at, at + len).replace(/\0+$/, "") }
    }
    // glibc: a dynamic image whose bytes (up to the next image, at most 8 MiB) name libc.so.6
    const glibc = dynamic && b.subarray(o, Math.min(end, o + (8 << 20))).includes("libc.so.6")
    out.push({ offset: o, arches: i.arches, type, interp, dynamic, glibc })
  }
  console.log(JSON.stringify(out))' "$BIN" "$SRC/script/native-arch.ts")
echo "[oc] embedded images: $IMAGES"

# --- 7. package (guysoft/opencode-termux v2 zip layout) ------------------------------------------------------------
say "7/7 package"
ZIP=opencode2-$VERSION-android-aarch64.zip
STAGE=$WORK/stage; fresh_dir "$STAGE"
cp "$BIN" "$STAGE/opencode2.bin"
cp "$HERE/opencode2.wrapper.sh" "$STAGE/opencode2"
files=(opencode2 opencode2.bin)
if [ -n "${LIBOPENTUI:-}" ]; then cp "$LIBOPENTUI" "$STAGE/libopentui.so"; files+=(libopentui.so); fi
# MIT asks for the notice in every copy: OpenCode's own LICENSE from the pinned source, and this repo's NOTICE
cp "$SRC/LICENSE" "$STAGE/LICENSE"; cp "$HERE/NOTICE" "$STAGE/NOTICE"; files+=(LICENSE NOTICE)
chmod 0644 "$STAGE"/*; chmod 0755 "$STAGE/opencode2" "$STAGE/opencode2.bin"; [ ! -f "$STAGE/libopentui.so" ] || chmod 0755 "$STAGE/libopentui.so"
touch -h -d "@$SOURCE_DATE_EPOCH" "$STAGE"/*
(cd "$STAGE" && TZ=UTC zip -X -9 -q "$OUT/$ZIP" "${files[@]}")
(cd "$OUT" && sha256sum "$ZIP" > SHA256SUMS)
ZIP_SHA=$(sha_of "$OUT/$ZIP")
BIN_SHA=$(sha_of "$BIN")
FILES="${files[*]}"
PATCHES=$(for p in "$HERE"/patches/*.patch; do printf '%s=%s ' "$(basename "$p")" "$(sha_of "$p")"; done)
TOTAL_S=$(( $(date +%s) - T0 ))
export VERSION OPENCODE_CHANNEL UPSTREAM_REPO TAG SHA VERSION_UP ZIP ZIP_SHA OUT BIN BIN_SHA FILES IMAGES BUN_VERSION HOST_ZIP \
  BUN_SHA256_ANDROID_AARCH64 PATCHES AUDIT SOURCE_DATE_EPOCH BUILD_S TOTAL_S RUN_URL="${RUN_URL:-}"
"$BUN" -e '
  const [o, f] = [process.env, require("fs")]
  const m = { schema: 1, version: o.VERSION, channel: o.OPENCODE_CHANNEL,
    upstream: { repo: o.UPSTREAM_REPO, tag: o.TAG, sha: o.SHA, version: o.VERSION_UP },
    asset: { name: o.ZIP, sha256: o.ZIP_SHA, bytes: f.statSync(o.OUT + "/" + o.ZIP).size, entries: o.FILES.split(" "), entry: "opencode2.bin", libDir: "." },
    binary: { sha256: o.BIN_SHA, bytes: f.statSync(o.BIN).size, interpreter: "/system/bin/linker64", embedded: JSON.parse(o.IMAGES) },
    bun: { version: o.BUN_VERSION, host: o.HOST_ZIP, android_runtime_sha256: o.BUN_SHA256_ANDROID_AARCH64 },
    patches: Object.fromEntries(o.PATCHES.split(" ").filter(Boolean).map(p => p.split("="))),
    audit: JSON.parse(o.AUDIT), built_at: new Date().toISOString(), source_date_epoch: Number(o.SOURCE_DATE_EPOCH),
    build_seconds: Number(o.BUILD_S), total_seconds: Number(o.TOTAL_S), run_url: o.RUN_URL || null }
  f.writeFileSync(o.OUT + "/manifest.json", JSON.stringify(m, null, 2) + "\n")'
echo "[oc] DONE $VERSION: $ZIP ($(stat -c %s "$OUT/$ZIP") bytes, sha256 $ZIP_SHA), binary $(stat -c %s "$BIN") bytes; build.ts ${BUILD_S} s, total ${TOTAL_S} s"
