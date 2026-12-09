#!/usr/bin/env bash
set -euo pipefail

VERSION=""
URL=""
FALLBACK_URL=""
SHA512=""
TARGET_CPU=""
OUTPUT_DIR=""
WORK_DIR=""

usage() {
    cat <<'EOF'
Usage: build-linux-binutils.sh \
  --version <ver> \
  --url <tarball-url> \
  [--fallback-url <tarball-url>] \
  --sha512 <hex> \
  --target-cpu <x86_64|aarch64> \
  --output-dir <dir> \
  [--work-dir <dir>]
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
        --target-cpu)
            TARGET_CPU="${2:-}"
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

for req_name in VERSION URL SHA512 TARGET_CPU OUTPUT_DIR; do
    if [ -z "${!req_name}" ]; then
        echo "Error: Missing required argument for $req_name" >&2
        usage >&2
        exit 1
    fi
done

case "$TARGET_CPU" in
    x86_64)
        GNU_TARGET="x86_64-linux-gnu"
        EXPECTED_EMUL="elf_x86_64"
        ;;
    aarch64)
        GNU_TARGET="aarch64-linux-gnu"
        EXPECTED_EMUL="aarch64linux"
        ;;
    *)
        echo "Error: Unsupported --target-cpu '$TARGET_CPU' (expected x86_64 or aarch64)" >&2
        exit 1
        ;;
esac

SHA512="$(printf '%s' "$SHA512" | tr '[:upper:]' '[:lower:]')"
if [ -z "$WORK_DIR" ]; then
    WORK_DIR="$OUTPUT_DIR/.build-work"
fi

TOOLS=(as ld ar strip objcopy)

verify_static_binary() {
    local bin_path="$1"
    if [ ! -f "$bin_path" ] || [ ! -x "$bin_path" ]; then
        echo "Error: Binary missing or not executable: $bin_path" >&2
        return 1
    fi

    if command -v readelf >/dev/null 2>&1; then
        local phdrs
        phdrs="$(readelf -l "$bin_path" 2>/dev/null || true)"
        if [ -z "$phdrs" ]; then
            echo "Error: readelf failed to inspect $bin_path" >&2
            return 1
        fi
        if printf '%s\n' "$phdrs" | grep -qE '(^|[[:space:]])(INTERP|DYNAMIC)([[:space:]]|$)'; then
            echo "Error: Binary is NOT statically linked (INTERP or DYNAMIC header found): $bin_path" >&2
            printf '%s\n' "$phdrs" >&2
            return 1
        fi
    elif command -v file >/dev/null 2>&1; then
        local file_out
        file_out="$(file "$bin_path")"
        if ! printf '%s\n' "$file_out" | grep -q 'statically linked'; then
            echo "Error: Binary is NOT statically linked: $file_out" >&2
            return 1
        fi
    else
        echo "Error: Neither 'readelf' nor 'file' is available to verify static ELF linkage." >&2
        return 1
    fi

    if ! "$bin_path" --version >/dev/null 2>&1; then
        echo "Error: Smoke check '$bin_path --version' failed." >&2
        return 1
    fi
}

check_cached_outputs() {
    local dir="$1"
    local tool
    for tool in "${TOOLS[@]}"; do
        verify_static_binary "$dir/$tool" || return 1
    done
    if ! "$dir/ld" -V 2>&1 | grep -q "$EXPECTED_EMUL"; then
        echo "Error: Cached ld does not support expected emulation '$EXPECTED_EMUL'." >&2
        return 1
    fi
}

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
if check_cached_outputs "$OUTPUT_DIR" 2>/dev/null; then
    echo " [OK] Using cached static GNU Binutils $VERSION ($TARGET_CPU) in $OUTPUT_DIR"
    exit 0
fi

# Detect static musl C compiler
if command -v musl-gcc >/dev/null 2>&1; then
    STATIC_CC="musl-gcc"
elif ldd --version 2>&1 | grep -qi musl; then
    STATIC_CC="gcc"
else
    echo "Error: 'musl-gcc' not found. Install 'musl-tools' (Ubuntu/Debian) or build inside Alpine." >&2
    exit 1
fi
echo "Using static C compiler: $STATIC_CC"

mkdir -p "$WORK_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
TARBALL="$WORK_DIR/binutils-$VERSION.tar.xz"

verify_tarball_sha512() {
    local file_path="$1"
    local actual
    actual="$(sha512sum "$file_path" | awk '{print tolower($1)}')"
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
    echo "Verified SHA-512 checksum for binutils-$VERSION.tar.xz"
fi

SRC_PARENT="$WORK_DIR/src"
SRC_DIR="$SRC_PARENT/binutils-$VERSION"
if [ ! -f "$SRC_DIR/configure" ]; then
    rm -rf "$SRC_PARENT"
    mkdir -p "$SRC_PARENT"
    echo "Extracting $TARBALL..."
    tar -xJf "$TARBALL" -C "$SRC_PARENT"
    if [ ! -f "$SRC_DIR/configure" ]; then
        echo "Error: Expected '$SRC_DIR/configure' after extraction." >&2
        exit 1
    fi
fi

BUILD_DIR="$WORK_DIR/build-$VERSION-$TARGET_CPU"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

echo "Configuring GNU Binutils $VERSION for $GNU_TARGET..."
(
    cd "$BUILD_DIR"
    CC="$STATIC_CC" \
    CFLAGS="-O2" \
    LDFLAGS="-static" \
    "$SRC_DIR/configure" \
        --prefix=/usr \
        --target="$GNU_TARGET" \
        --program-prefix="" \
        --disable-shared \
        --enable-static \
        --disable-nls \
        --disable-plugins \
        --disable-gold \
        --disable-gprof \
        --disable-gprofng \
        --disable-gdb \
        --disable-sim \
        --disable-libdecnumber \
        --disable-readline \
        --disable-werror \
        --without-zstd \
        --without-xxhash \
        --without-msgpack \
        --without-debuginfod
)

NPROC="$(nproc 2>/dev/null || echo 2)"
echo "Configuring subdirectories and building static GNU Binutils ($NPROC parallel jobs)..."
make -C "$BUILD_DIR" -j"$NPROC" MAKEINFO=true \
    configure-bfd configure-opcodes configure-libiberty configure-zlib configure-libsframe \
    configure-libctf configure-gas configure-ld configure-binutils
make -C "$BUILD_DIR" -j"$NPROC" MAKEINFO=true \
    all-bfd all-opcodes all-libiberty all-zlib all-libsframe all-libctf
make -C "$BUILD_DIR" -j"$NPROC" MAKEINFO=true LDFLAGS="-all-static" \
    all-gas all-ld all-binutils

STAGE_DIR="$WORK_DIR/stage-$VERSION-$TARGET_CPU"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"

cp "$BUILD_DIR/gas/as-new" "$STAGE_DIR/as"
cp "$BUILD_DIR/ld/ld-new" "$STAGE_DIR/ld"
cp "$BUILD_DIR/binutils/ar" "$STAGE_DIR/ar"
cp "$BUILD_DIR/binutils/strip-new" "$STAGE_DIR/strip"
cp "$BUILD_DIR/binutils/objcopy" "$STAGE_DIR/objcopy"

chmod 0755 "$STAGE_DIR/as" "$STAGE_DIR/ld" "$STAGE_DIR/ar" "$STAGE_DIR/strip" "$STAGE_DIR/objcopy"

# Strip symbols with the freshly built static strip binary
"$STAGE_DIR/strip" --strip-unneeded "$STAGE_DIR/as" "$STAGE_DIR/ld" "$STAGE_DIR/ar" "$STAGE_DIR/objcopy"
cp "$STAGE_DIR/strip" "$STAGE_DIR/strip.tmp"
"$STAGE_DIR/strip.tmp" --strip-unneeded "$STAGE_DIR/strip"
rm -f "$STAGE_DIR/strip.tmp"

for tool in "${TOOLS[@]}"; do
    verify_static_binary "$STAGE_DIR/$tool"
done

if ! "$STAGE_DIR/ld" -V 2>&1 | grep -q "$EXPECTED_EMUL"; then
    echo "Error: Built ld does not list expected emulation '$EXPECTED_EMUL'." >&2
    "$STAGE_DIR/ld" -V >&2 || true
    exit 1
fi

for tool in "${TOOLS[@]}"; do
    mv -f "$STAGE_DIR/$tool" "$OUTPUT_DIR/$tool"
    chmod 0755 "$OUTPUT_DIR/$tool"
done

echo " [OK] Built and verified static GNU Binutils $VERSION ($TARGET_CPU) in $OUTPUT_DIR:"
ls -lh "$OUTPUT_DIR/as" "$OUTPUT_DIR/ld" "$OUTPUT_DIR/ar" "$OUTPUT_DIR/strip" "$OUTPUT_DIR/objcopy"
