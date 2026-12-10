#!/usr/bin/env bash
set -euo pipefail

VERSION=""
URL=""
FALLBACK_URL=""
SHA512=""
HOST_TRIPLET=""
OUTPUT_DIR=""
WORK_DIR=""
HOST_CC=""
HOST_ARG=""

usage() {
    cat <<'EOF'
Usage: build-cross-tools-linux.sh \
  --version <ver> \
  --url <tarball-url> \
  [--fallback-url <tarball-url>] \
  --sha512 <hex> \
  --host-triplet <x86_64-linux|aarch64-linux|x86_64-darwin|aarch64-darwin|x86_64-win64|aarch64-win64> \
  --output-dir <dir> \
  [--work-dir <dir>] \
  [--cc <compiler>] \
  [--host <autoconf-host-triplet>]
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --version)
            VERSION="${2:-}"
            shift 2
            ;;
        --url)
            URL="${2:-}"
            shift 2
            ;;
        --fallback-url)
            FALLBACK_URL="${2:-}"
            shift 2
            ;;
        --sha512)
            SHA512="${2:-}"
            shift 2
            ;;
        --host-triplet)
            HOST_TRIPLET="${2:-}"
            shift 2
            ;;
        --output-dir)
            OUTPUT_DIR="${2:-}"
            shift 2
            ;;
        --work-dir)
            WORK_DIR="${2:-}"
            shift 2
            ;;
        --cc)
            HOST_CC="${2:-}"
            shift 2
            ;;
        --host)
            HOST_ARG="${2:-}"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'" >&2
            usage >&2
            exit 1
            ;;
    esac
done

for req_name in VERSION URL SHA512 HOST_TRIPLET OUTPUT_DIR; do
    if [ -z "${!req_name}" ]; then
        echo "Error: Missing required argument for $req_name" >&2
        usage >&2
        exit 1
    fi
done

case "$HOST_TRIPLET" in
    x86_64-linux|aarch64-linux|x86_64-darwin|aarch64-darwin|x86_64-win64|aarch64-win64)
        HOST_CPU="${HOST_TRIPLET%-*}"
        HOST_OS="${HOST_TRIPLET#*-}"
        ;;
    *)
        echo "Error: Unsupported --host-triplet '$HOST_TRIPLET'" >&2
        exit 1
        ;;
esac

EXE_EXT=""
if [ "$HOST_OS" = "win64" ]; then
    EXE_EXT=".exe"
fi

SHA512="$(printf '%s' "$SHA512" | tr '[:upper:]' '[:lower:]')"
if [ -z "$WORK_DIR" ]; then
    WORK_DIR="$OUTPUT_DIR/.cross-tools-work"
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

mkdir -p "$OUTPUT_DIR" "$WORK_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"

TARBALL="$WORK_DIR/binutils-$VERSION.tar.xz"

verify_tarball_sha512() {
    local file_path="$1"
    local actual
    if command -v sha512sum >/dev/null 2>&1; then
        actual="$(sha512sum "$file_path" | awk '{print tolower($1)}')"
    elif command -v shasum >/dev/null 2>&1; then
        actual="$(shasum -a 512 "$file_path" | awk '{print tolower($1)}')"
    else
        actual="$(python3 -c 'import hashlib,sys; print(hashlib.sha512(open(sys.argv[1],"rb").read()).hexdigest().lower())' "$file_path")"
    fi
    [ "$actual" = "$SHA512" ]
}

download_file() {
    local src_url="$1"
    local dest="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 "$src_url" -o "$dest"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO "$dest" "$src_url"
    else
        echo "Error: Either 'curl' or 'wget' is required to download $src_url" >&2
        return 1
    fi
}

if [ -f "$TARBALL" ] && verify_tarball_sha512 "$TARBALL"; then
    echo "Using cached tarball $TARBALL (SHA-512 verified)"
else
    rm -f "$TARBALL"
    echo "Downloading GNU Binutils $VERSION from $URL..."
    if ! download_file "$URL" "$TARBALL"; then
        if [ -n "$FALLBACK_URL" ]; then
            echo "Primary download failed; trying fallback $FALLBACK_URL..." >&2
            rm -f "$TARBALL"
            download_file "$FALLBACK_URL" "$TARBALL"
        else
            exit 1
        fi
    fi
    if ! verify_tarball_sha512 "$TARBALL"; then
        echo "Error: SHA-512 checksum mismatch for $TARBALL!" >&2
        rm -f "$TARBALL"
        exit 1
    fi
fi

SRC_PARENT="$WORK_DIR/src"
SRC_DIR="$SRC_PARENT/binutils-$VERSION"
if [ ! -f "$SRC_DIR/configure" ]; then
    rm -rf "$SRC_PARENT"
    mkdir -p "$SRC_PARENT"
    echo "Extracting $TARBALL..."
    tar -xJf "$TARBALL" -C "$SRC_PARENT"
fi

# Determine compiler & linker flags per host platform
HOST_CFLAGS="-O2"
HOST_LDFLAGS=""
MAKE_LINK_LDFLAGS=""
USE_STATIC_STRIP=true

if [ "$HOST_OS" = "linux" ]; then
    if [ -z "$HOST_CC" ]; then
        if command -v musl-gcc >/dev/null 2>&1; then
            HOST_CC="musl-gcc"
        elif command -v gcc >/dev/null 2>&1; then
            HOST_CC="gcc"
        else
            HOST_CC="cc"
        fi
    fi
    HOST_LDFLAGS="-static"
    MAKE_LINK_LDFLAGS="-all-static"
elif [ "$HOST_OS" = "darwin" ]; then
    if [ -z "$HOST_CC" ]; then
        HOST_CC="clang"
    fi
    if [ "$HOST_CPU" = "aarch64" ]; then
        HOST_CFLAGS="-O2 -arch arm64 -mmacosx-version-min=11.0"
        HOST_LDFLAGS="-arch arm64 -mmacosx-version-min=11.0"
    else
        HOST_CFLAGS="-O2 -arch x86_64 -mmacosx-version-min=10.15"
        HOST_LDFLAGS="-arch x86_64 -mmacosx-version-min=10.15"
    fi
    MAKE_LINK_LDFLAGS="$HOST_LDFLAGS"
elif [ "$HOST_OS" = "win64" ]; then
    if [ -z "$HOST_CC" ]; then
        if command -v "${HOST_CPU}-w64-mingw32-gcc" >/dev/null 2>&1; then
            HOST_CC="${HOST_CPU}-w64-mingw32-gcc"
        elif command -v gcc >/dev/null 2>&1; then
            HOST_CC="gcc"
        else
            HOST_CC="clang"
        fi
    fi
    if [ -z "$HOST_ARG" ]; then
        HOST_ARG="${HOST_CPU}-w64-mingw32"
    fi
    HOST_LDFLAGS="-static"
    MAKE_LINK_LDFLAGS="-static"
fi

PACK_ID="nikrun-cross-tools-linux-$VERSION-$HOST_TRIPLET"
PACK_STAGE="$WORK_DIR/stage-$PACK_ID"
rm -rf "$PACK_STAGE"
mkdir -p "$PACK_STAGE/bin" "$PACK_STAGE/licenses"

TOOLS=(as ld ar strip objcopy)

build_target_binutils() {
    local target_triplet="$1"
    local gnu_target="$2"
    local pfx="${target_triplet}-"
    local build_dir="$WORK_DIR/build-$VERSION-$HOST_TRIPLET-$target_triplet"

    rm -rf "$build_dir"
    mkdir -p "$build_dir"

    echo "==> Configuring GNU Binutils $VERSION (host=$HOST_TRIPLET -> target=$gnu_target)..."
    local cfg_args=(
        "--prefix=/usr"
        "--target=$gnu_target"
        "--with-sysroot=/nonexistent"
        "--program-prefix=$pfx"
        "--disable-shared"
        "--enable-static"
        "--disable-nls"
        "--disable-plugins"
        "--disable-gold"
        "--disable-gprof"
        "--disable-gprofng"
        "--disable-gdb"
        "--disable-sim"
        "--disable-libdecnumber"
        "--disable-readline"
        "--disable-werror"
        "--without-zstd"
        "--without-xxhash"
        "--without-msgpack"
        "--without-debuginfod"
    )
    if [ -n "$HOST_ARG" ]; then
        cfg_args+=("--host=$HOST_ARG")
    fi
    local zlib_cfg_target="configure-zlib"
    local zlib_all_target="all-zlib"
    if [ "$HOST_OS" = "darwin" ]; then
        cfg_args+=("--with-system-zlib")
        zlib_cfg_target=""
        zlib_all_target=""
    fi

    (
        cd "$build_dir"
        CC="$HOST_CC" \
        CFLAGS="$HOST_CFLAGS" \
        LDFLAGS="$HOST_LDFLAGS" \
        "$SRC_DIR/configure" "${cfg_args[@]}"
    )

    local nproc_val
    nproc_val="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
    echo "==> Building static GNU Binutils for $target_triplet ($nproc_val jobs)..."
    make -C "$build_dir" -j"$nproc_val" MAKEINFO=true \
        configure-bfd configure-opcodes configure-libiberty $zlib_cfg_target configure-libsframe \
        configure-libctf configure-gas configure-ld configure-binutils
    make -C "$build_dir" -j"$nproc_val" MAKEINFO=true \
        all-bfd all-opcodes all-libiberty $zlib_all_target all-libsframe all-libctf
    make -C "$build_dir" -j"$nproc_val" MAKEINFO=true LDFLAGS="$MAKE_LINK_LDFLAGS" \
        all-gas all-ld all-binutils

    cp "$build_dir/gas/as-new$EXE_EXT"         "$PACK_STAGE/bin/${pfx}as$EXE_EXT"
    cp "$build_dir/ld/ld-new$EXE_EXT"          "$PACK_STAGE/bin/${pfx}ld$EXE_EXT"
    cp "$build_dir/binutils/ar$EXE_EXT"        "$PACK_STAGE/bin/${pfx}ar$EXE_EXT"
    cp "$build_dir/binutils/strip-new$EXE_EXT" "$PACK_STAGE/bin/${pfx}strip$EXE_EXT"
    cp "$build_dir/binutils/objcopy$EXE_EXT"   "$PACK_STAGE/bin/${pfx}objcopy$EXE_EXT"

    chmod 0755 "$PACK_STAGE/bin/${pfx}"*

    # Strip tools when host tools or host OS supports stripping cleanly
    local strip_cmd=""
    if [ "$HOST_OS" = "linux" ]; then
        strip_cmd="$PACK_STAGE/bin/${pfx}strip$EXE_EXT"
    elif command -v "${HOST_ARG:+$HOST_ARG-}strip" >/dev/null 2>&1; then
        strip_cmd="${HOST_ARG:+$HOST_ARG-}strip"
    elif [ "$HOST_OS" != "win64" ] && command -v strip >/dev/null 2>&1; then
        strip_cmd="strip"
    fi

    if [ -n "$strip_cmd" ]; then
        if [ "$HOST_OS" = "darwin" ]; then
            "$strip_cmd" -x "$PACK_STAGE/bin/${pfx}"* || true
        else
            for t in as ld ar objcopy strip; do
                if [ "$t" = "strip" ] && [ "$strip_cmd" = "$PACK_STAGE/bin/${pfx}strip$EXE_EXT" ]; then
                    cp "$PACK_STAGE/bin/${pfx}strip$EXE_EXT" "$PACK_STAGE/bin/${pfx}strip.tmp$EXE_EXT"
                    "$PACK_STAGE/bin/${pfx}strip.tmp$EXE_EXT" --strip-unneeded "$PACK_STAGE/bin/${pfx}strip$EXE_EXT" || true
                    rm -f "$PACK_STAGE/bin/${pfx}strip.tmp$EXE_EXT"
                else
                    "$strip_cmd" --strip-unneeded "$PACK_STAGE/bin/${pfx}$t$EXE_EXT" || true
                fi
            done
        fi
    fi

    # Verify native Linux/ELF binaries are statically linked when readelf exists
    if [ "$HOST_OS" = "linux" ] && command -v readelf >/dev/null 2>&1; then
        for t in "${TOOLS[@]}"; do
            local bin_p="$PACK_STAGE/bin/${pfx}$t$EXE_EXT"
            local phdrs
            phdrs="$(readelf -l "$bin_p" 2>/dev/null || true)"
            if printf '%s\n' "$phdrs" | grep -qE '(^|[[:space:]])(INTERP|DYNAMIC)([[:space:]]|$)'; then
                echo "Error: Binary is NOT statically linked: $bin_p" >&2
                exit 1
            fi
        done
    fi
}

build_target_binutils "x86_64-linux"  "x86_64-linux-gnu"
build_target_binutils "aarch64-linux" "aarch64-linux-gnu"

BUILT_AT_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

cat > "$PACK_STAGE/tools-manifest.json" <<EOF
{
  "schemaVersion": 1,
  "kind": "cross-tools",
  "id": "$PACK_ID",
  "version": "$VERSION",
  "host": {
    "os": "$HOST_OS",
    "cpu": "$HOST_CPU",
    "triplet": "$HOST_TRIPLET"
  },
  "targetOs": "linux",
  "targets": [
    "x86_64-linux",
    "aarch64-linux"
  ],
  "builtAtUtc": "$BUILT_AT_UTC",
  "paths": {
    "bin": "bin",
    "prefixes": {
      "x86_64-linux": "x86_64-linux-",
      "aarch64-linux": "aarch64-linux-"
    }
  }
}
EOF

if [ -f "$REPO_ROOT/LICENSE" ]; then
    cp "$REPO_ROOT/LICENSE" "$PACK_STAGE/licenses/COPYING.GPLv3.txt"
fi

cat > "$PACK_STAGE/licenses/THIRD-PARTY-NOTICES.txt" <<EOF
Nikrun Cross-Tools Pack ($PACK_ID)
====================================================

Tools      : GNU Binutils $VERSION (as, ld, ar, strip, objcopy)
Host       : $HOST_TRIPLET
Target OS  : linux (x86_64-linux, aarch64-linux)
License    : GNU General Public License v3.0 or later (see COPYING.GPLv3.txt)
EOF

ZIP_PATH="$OUTPUT_DIR/$PACK_ID.zip"
rm -f "$ZIP_PATH"

python3 - "$PACK_STAGE" "$ZIP_PATH" <<'PYEOF'
import os, stat, sys, zipfile

stage_dir, zip_path = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(zip_path, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
    for root, dirs, files in os.walk(stage_dir):
        dirs.sort()
        files.sort()
        for fname in files:
            full_path = os.path.join(root, fname)
            rel_path = os.path.relpath(full_path, stage_dir).replace('\\', '/')
            zinfo = zipfile.ZipInfo(rel_path)
            st = os.stat(full_path)
            is_exec = rel_path.startswith('bin/')
            mode = 0o100755 if is_exec else 0o100644
            zinfo.external_attr = (mode & 0xFFFF) << 16
            zinfo.compress_type = zipfile.ZIP_DEFLATED
            with open(full_path, 'rb') as f:
                zf.writestr(zinfo, f.read())
PYEOF

echo " [OK] Created Cross-Tools Pack: $ZIP_PATH"
