#!/usr/bin/env bash
set -euo pipefail

# Cross-compile and package zls for mainstream platforms and architectures.
# Outputs release archives and SHA256SUMS.txt into $OUT_DIR (default: ./dist).
#
# Toolchain resolution: ZIG=/path/to/zig > `rig zig env` (honors RIG_ZIG & rig.zon) > `zig env` in PATH.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

OPTIMIZE="${ZLS_RELEASE_OPTIMIZE:-ReleaseFast}"
STRIP="${ZLS_RELEASE_STRIP:-true}"
SKIP_TESTS="${ZLS_RELEASE_SKIP_TESTS:-0}"
OUT_DIR_RAW="${1:-$ROOT_DIR/dist}"

if [[ -n "${ZLS_RELEASE_TARGETS:-}" ]]; then
  read -r -a TARGETS <<< "$ZLS_RELEASE_TARGETS"
else
  TARGETS=(
    "aarch64-macos"
    "x86_64-macos"
    "x86_64-linux-musl"
    "aarch64-linux-musl"
    "x86_64-windows-gnu"
    "aarch64-windows-gnu"
  )
fi

extract_zon_field() {
  sed -n "s/^[[:space:]]*\.$1[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1
}

# Pin the concrete zig binary once so multi-target builds never drift or re-query index.json.
if [[ -n "${ZIG:-}" ]]; then
  ZIG_ENV_OUT="$("$ZIG" env)"
elif command -v rig >/dev/null 2>&1; then
  ZIG_ENV_OUT="$(rig zig env)"
elif [[ -n "${RIG_ZIG:-}" ]]; then
  echo "error: RIG_ZIG='$RIG_ZIG' requires 'rig' in PATH" >&2
  exit 1
else
  ZIG_ENV_OUT="$(zig env)"
fi

ZIG_BIN="$(printf '%s\n' "$ZIG_ENV_OUT" | extract_zon_field zig_exe)"
ZIG_VERSION="$(printf '%s\n' "$ZIG_ENV_OUT" | extract_zon_field version)"
if [[ -z "$ZIG_BIN" || ! -x "$ZIG_BIN" || -z "$ZIG_VERSION" ]]; then
  echo "error: failed to resolve zig executable/version from 'zig env'" >&2
  exit 1
fi

if [[ "$ZIG_VERSION" == *-dev* ]]; then
  # Strip "+<commit>" build metadata to match `build.zig`'s automatic dev version.
  VERSION="${ZIG_VERSION%%+*}"
else
  BUILD_ZON_VERSION="$(extract_zon_field version < "$ROOT_DIR/build.zig.zon")"
  RIG_ZON_VERSION="$(extract_zon_field version < "$ROOT_DIR/rig.zon")"
  if [[ -z "$BUILD_ZON_VERSION" || "$BUILD_ZON_VERSION" != "$RIG_ZON_VERSION" ]]; then
    echo "error: build.zig.zon ($BUILD_ZON_VERSION) != rig.zon ($RIG_ZON_VERSION); run 'rig sync'" >&2
    exit 1
  fi
  VERSION="$BUILD_ZON_VERSION"
fi

SEMVER_RE='^([0-9]+\.[0-9]+)\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
if [[ ! "$VERSION" =~ $SEMVER_RE ]]; then
  echo "error: invalid SemVer version '$VERSION'" >&2
  exit 1
fi
VER_MINOR="${BASH_REMATCH[1]}"

if [[ ! "$ZIG_VERSION" =~ $SEMVER_RE ]]; then
  echo "error: unrecognized Zig SemVer '$ZIG_VERSION'" >&2
  exit 1
fi
ZIG_MINOR="${BASH_REMATCH[1]}"

ZIG_CHANNEL=$([[ "$ZIG_VERSION" == *-dev* ]] && echo dev || echo stable)
VER_CHANNEL=$([[ "$VERSION" == *-dev* ]] && echo dev || echo stable)
if [[ "$ZIG_MINOR" != "$VER_MINOR" || "$ZIG_CHANNEL" != "$VER_CHANNEL" ]]; then
  echo "error: zls version '$VERSION' does not match Zig toolchain '$ZIG_VERSION' (major.minor/channel mismatch)" >&2
  exit 1
fi

echo "Packaging zls v${VERSION} (optimize=${OPTIMIZE}, strip=${STRIP})"
echo "Zig toolchain: ${ZIG_VERSION} (${ZIG_BIN})"

if command -v sha256sum >/dev/null 2>&1; then
  SHA256_CMD=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  SHA256_CMD=(shasum -a 256)
else
  echo "error: neither sha256sum nor shasum found" >&2
  exit 1
fi

if [[ "$SKIP_TESTS" != "1" ]]; then
  echo "==> Running unit tests (zig build test-unit)..."
  "$ZIG_BIN" build test-unit
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

rm -rf "$OUT_DIR_RAW"
mkdir -p "$OUT_DIR_RAW"
OUT_DIR="$(cd "$OUT_DIR_RAW" && pwd)"

ARCHIVES=()

for target in "${TARGETS[@]}"; do
  echo "==> Building ${target}..."
  prefix_dir="${WORK_DIR}/prefix-${target}"
  pkg_name="zls-${VERSION}-${target}"
  stage_dir="${WORK_DIR}/${pkg_name}"

  "$ZIG_BIN" build \
    --prefix "$prefix_dir" \
    -Dtarget="$target" \
    -Doptimize="$OPTIMIZE" \
    -Dstrip="$STRIP"

  mkdir -p "$stage_dir"
  cp "$ROOT_DIR/LICENSE" "$ROOT_DIR/README.md" "$stage_dir/"

  if [[ "$target" == *-windows-* ]]; then
    cp "${prefix_dir}/bin/zls.exe" "$stage_dir/"
    archive="${pkg_name}.zip"
    (cd "$WORK_DIR" && zip -q -r -X "${OUT_DIR}/${archive}" "$pkg_name")
  else
    cp "${prefix_dir}/bin/zls" "$stage_dir/"
    archive="${pkg_name}.tar.gz"
    COPYFILE_DISABLE=1 tar -czf "${OUT_DIR}/${archive}" -C "$WORK_DIR" "$pkg_name"
  fi

  ARCHIVES+=("$archive")
done

(cd "$OUT_DIR" && "${SHA256_CMD[@]}" "${ARCHIVES[@]}" > SHA256SUMS.txt)

echo ""
echo "Release artifacts written to ${OUT_DIR}:"
ls -lh "$OUT_DIR"
