#!/usr/bin/env bash
set -euo pipefail

TARGET_TRIPLET=""
OUTPUT_DIR=""
WORK_DIR=""
MIRROR_URL="https://deb.debian.org/debian"
SUITE="bullseye"
BASELINE="glibc-2.31"
DISTRO="debian-11"

usage() {
    cat <<'EOF'
Usage: build-linux-sysroot.sh \
  --target-triplet <x86_64-linux|aarch64-linux> \
  --output-dir <dir> \
  [--work-dir <dir>] \
  [--mirror <url>] \
  [--suite <bullseye>] \
  [--baseline <glibc-2.31>] \
  [--distro <debian-11>]
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --target-triplet)
            TARGET_TRIPLET="${2:-}"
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
        --mirror)
            MIRROR_URL="${2:-}"
            shift 2
            ;;
        --suite)
            SUITE="${2:-}"
            shift 2
            ;;
        --baseline)
            BASELINE="${2:-}"
            shift 2
            ;;
        --distro)
            DISTRO="${2:-}"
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

for req_name in TARGET_TRIPLET OUTPUT_DIR; do
    if [ -z "${!req_name}" ]; then
        echo "Error: Missing required argument for $req_name" >&2
        usage >&2
        exit 1
    fi
done

case "$TARGET_TRIPLET" in
    x86_64-linux)
        TARGET_CPU="x86_64"
        DEB_ARCH="amd64"
        MULTIARCH="x86_64-linux-gnu"
        DYN_LINKER="/lib64/ld-linux-x86-64.so.2"
        DYN_LINKER_NAME="ld-linux-x86-64.so.2"
        LIBC_LDSO="/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
        ;;
    aarch64-linux)
        TARGET_CPU="aarch64"
        DEB_ARCH="arm64"
        MULTIARCH="aarch64-linux-gnu"
        DYN_LINKER="/lib/ld-linux-aarch64.so.1"
        DYN_LINKER_NAME="ld-linux-aarch64.so.1"
        LIBC_LDSO="/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1"
        ;;
    *)
        echo "Error: Unsupported --target-triplet '$TARGET_TRIPLET' (expected x86_64-linux or aarch64-linux)" >&2
        exit 1
        ;;
esac

MIRROR_URL="${MIRROR_URL%/}"
if [ -z "$WORK_DIR" ]; then
    WORK_DIR="$OUTPUT_DIR/.sysroot-work"
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

mkdir -p "$OUTPUT_DIR" "$WORK_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"

PACK_ID="nikrun-sysroot-${BASELINE}-${TARGET_TRIPLET}"
PACK_STAGE="$WORK_DIR/stage-$PACK_ID"
DEB_DIR="$WORK_DIR/debs-$TARGET_TRIPLET"
EXTRACT_DIR="$WORK_DIR/raw-$TARGET_TRIPLET"
SYSROOT_DIR="$PACK_STAGE/sysroot"

rm -rf "$PACK_STAGE" "$EXTRACT_DIR"
mkdir -p "$DEB_DIR" "$EXTRACT_DIR" "$PACK_STAGE/licenses" \
    "$SYSROOT_DIR/lib/$MULTIARCH" "$SYSROOT_DIR/usr/lib/$MULTIARCH"
if [ "$TARGET_CPU" = "x86_64" ]; then
    mkdir -p "$SYSROOT_DIR/lib64"
fi

PACKAGES_XZ="$DEB_DIR/Packages.xz"
PACKAGES_URL="$MIRROR_URL/dists/$SUITE/main/binary-$DEB_ARCH/Packages.xz"
echo "==> Downloading Debian $SUITE ($DEB_ARCH) package index from $PACKAGES_URL..."
curl -fsSL --retry 3 "$PACKAGES_URL" -o "$PACKAGES_XZ"

RESOLVED_LIST="$DEB_DIR/resolved-packages.txt"
python3 - "$PACKAGES_XZ" "$RESOLVED_LIST" <<'PYEOF'
import lzma, sys

wanted = {"libc6", "libc6-dev", "libgcc-s1", "libgcc-10-dev"}
pkgs_xz, out_path = sys.argv[1], sys.argv[2]

found = {}
cur = {}
with lzma.open(pkgs_xz, mode='rt', encoding='utf-8', errors='replace') as f:
    for raw_line in f:
        line = raw_line.rstrip('\n')
        if not line:
            pkg = cur.get('Package')
            if pkg in wanted and 'Filename' in cur and 'SHA256' in cur:
                found[pkg] = (cur.get('Version', ''), cur['Filename'], cur['SHA256'])
            cur = {}
            continue
        if not line.startswith((' ', '\t')) and ':' in line:
            k, v = line.split(':', 1)
            cur[k.strip()] = v.strip()
    if cur:
        pkg = cur.get('Package')
        if pkg in wanted and 'Filename' in cur and 'SHA256' in cur:
            found[pkg] = (cur.get('Version', ''), cur['Filename'], cur['SHA256'])

missing = sorted(wanted - set(found.keys()))
if missing:
    raise SystemExit(f"Missing packages in {pkgs_xz}: {', '.join(missing)}")

with open(out_path, 'w', encoding='utf-8') as out:
    for pkg in sorted(wanted):
        ver, fname, sha = found[pkg]
        out.write(f"{pkg}\t{ver}\t{fname}\t{sha}\n")
PYEOF

while IFS=$'\t' read -r pkg ver fname sha256; do
    deb_file="$DEB_DIR/${pkg}_${DEB_ARCH}.deb"
    need_dl=true
    if [ -f "$deb_file" ]; then
        actual_sha="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest().lower())' "$deb_file")"
        if [ "$actual_sha" = "$sha256" ]; then
            need_dl=false
        fi
    fi
    if [ "$need_dl" = true ]; then
        echo "==> Downloading $pkg ($ver)..."
        curl -fsSL --retry 3 "$MIRROR_URL/$fname" -o "$deb_file"
        actual_sha="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest().lower())' "$deb_file")"
        if [ "$actual_sha" != "$sha256" ]; then
            echo "Error: SHA-256 mismatch for $fname (expected $sha256, got $actual_sha)" >&2
            exit 1
        fi
    else
        echo "Using cached $pkg ($ver)"
    fi
    dpkg-deb -x "$deb_file" "$EXTRACT_DIR"
done < "$RESOLVED_LIST"

copy_real() {
    local src="$1"
    local dst="$2"
    if [ ! -e "$src" ]; then
        echo "Error: Expected file missing from extracted Debian packages: $src" >&2
        exit 1
    fi
    mkdir -p "$(dirname "$dst")"
    cp -L "$src" "$dst"
}

# Resolve dynamic linker (follow symlink if needed)
DYN_SRC=""
for cand in \
    "$EXTRACT_DIR$DYN_LINKER" \
    "$EXTRACT_DIR/usr$DYN_LINKER" \
    "$EXTRACT_DIR$LIBC_LDSO" \
    "$EXTRACT_DIR/lib/$MULTIARCH/$DYN_LINKER_NAME" \
    "$EXTRACT_DIR/usr/lib/$MULTIARCH/$DYN_LINKER_NAME"; do
    if [ -e "$cand" ]; then
        DYN_SRC="$cand"
        break
    fi
done
if [ -z "$DYN_SRC" ]; then
    echo "Error: Could not locate dynamic linker $DYN_LINKER_NAME in $EXTRACT_DIR" >&2
    exit 1
fi
copy_real "$DYN_SRC" "$SYSROOT_DIR$DYN_LINKER"
copy_real "$DYN_SRC" "$SYSROOT_DIR$LIBC_LDSO"

# Copy runtime shared libraries (actual ELF DSOs)
for so_name in libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0 librt.so.1 libresolv.so.2 libgcc_s.so.1; do
    so_src=""
    for dir_cand in "$EXTRACT_DIR/lib/$MULTIARCH" "$EXTRACT_DIR/usr/lib/$MULTIARCH"; do
        if [ -e "$dir_cand/$so_name" ]; then
            so_src="$dir_cand/$so_name"
            break
        fi
    done
    if [ -z "$so_src" ]; then
        echo "Error: Could not find runtime library $so_name in extracted Debian packages" >&2
        exit 1
    fi
    copy_real "$so_src" "$SYSROOT_DIR/lib/$MULTIARCH/$so_name"
done

# Optional libmvec.so.1 on x86_64 if referenced by libm
if [ -e "$EXTRACT_DIR/lib/$MULTIARCH/libmvec.so.1" ]; then
    copy_real "$EXTRACT_DIR/lib/$MULTIARCH/libmvec.so.1" "$SYSROOT_DIR/lib/$MULTIARCH/libmvec.so.1"
fi

# Copy CRT startup objects & static nonshared archives into sysroot/usr/lib/<multiarch>/
for obj_name in crt1.o Scrt1.o crti.o crtn.o libc_nonshared.a; do
    copy_real "$EXTRACT_DIR/usr/lib/$MULTIARCH/$obj_name" "$SYSROOT_DIR/usr/lib/$MULTIARCH/$obj_name"
done
if [ -e "$EXTRACT_DIR/usr/lib/$MULTIARCH/libpthread_nonshared.a" ]; then
    copy_real "$EXTRACT_DIR/usr/lib/$MULTIARCH/libpthread_nonshared.a" "$SYSROOT_DIR/usr/lib/$MULTIARCH/libpthread_nonshared.a"
fi

GCC_LIB_DIR="$(find "$EXTRACT_DIR/usr/lib/gcc" -name crtbegin.o -exec dirname {} \; | head -n 1)"
if [ -z "$GCC_LIB_DIR" ]; then
    echo "Error: Could not locate GCC crtbegin.o directory under $EXTRACT_DIR/usr/lib/gcc" >&2
    exit 1
fi
for gcc_file in crtbegin.o crtbeginS.o crtbeginT.o crtend.o crtendS.o libgcc.a libgcc_eh.a; do
    if [ -e "$GCC_LIB_DIR/$gcc_file" ]; then
        copy_real "$GCC_LIB_DIR/$gcc_file" "$SYSROOT_DIR/usr/lib/$MULTIARCH/$gcc_file"
    fi
done

# Replace unversioned .so symlinks / distro-specific scripts with deterministic symlink-free ld scripts
cat > "$SYSROOT_DIR/usr/lib/$MULTIARCH/libc.so" <<EOF
/* GNU ld script generated by nikrun sysroot builder */
GROUP ( /lib/$MULTIARCH/libc.so.6 /usr/lib/$MULTIARCH/libc_nonshared.a AS_NEEDED ( $LIBC_LDSO ) )
EOF

if [ -f "$SYSROOT_DIR/usr/lib/$MULTIARCH/libpthread_nonshared.a" ]; then
cat > "$SYSROOT_DIR/usr/lib/$MULTIARCH/libpthread.so" <<EOF
/* GNU ld script generated by nikrun sysroot builder */
GROUP ( /lib/$MULTIARCH/libpthread.so.0 /usr/lib/$MULTIARCH/libpthread_nonshared.a )
EOF
else
cat > "$SYSROOT_DIR/usr/lib/$MULTIARCH/libpthread.so" <<EOF
/* GNU ld script generated by nikrun sysroot builder */
INPUT ( /lib/$MULTIARCH/libpthread.so.0 )
EOF
fi

if [ -f "$SYSROOT_DIR/lib/$MULTIARCH/libmvec.so.1" ]; then
cat > "$SYSROOT_DIR/usr/lib/$MULTIARCH/libm.so" <<EOF
/* GNU ld script generated by nikrun sysroot builder */
GROUP ( /lib/$MULTIARCH/libm.so.6 AS_NEEDED ( /lib/$MULTIARCH/libmvec.so.1 ) )
EOF
else
cat > "$SYSROOT_DIR/usr/lib/$MULTIARCH/libm.so" <<EOF
/* GNU ld script generated by nikrun sysroot builder */
INPUT ( /lib/$MULTIARCH/libm.so.6 )
EOF
fi

cat > "$SYSROOT_DIR/usr/lib/$MULTIARCH/libdl.so" <<EOF
INPUT ( /lib/$MULTIARCH/libdl.so.2 )
EOF

cat > "$SYSROOT_DIR/usr/lib/$MULTIARCH/librt.so" <<EOF
INPUT ( /lib/$MULTIARCH/librt.so.1 )
EOF

cat > "$SYSROOT_DIR/usr/lib/$MULTIARCH/libresolv.so" <<EOF
INPUT ( /lib/$MULTIARCH/libresolv.so.2 )
EOF

cat > "$SYSROOT_DIR/usr/lib/$MULTIARCH/libgcc_s.so" <<EOF
INPUT ( /lib/$MULTIARCH/libgcc_s.so.1 )
EOF

# Sanity check: zero symlinks anywhere inside sysroot stage
if [ -n "$(find "$PACK_STAGE" -type l)" ]; then
    echo "Error: Symlinks detected in sysroot stage (must be symlink-free):" >&2
    find "$PACK_STAGE" -type l >&2
    exit 1
fi

BUILT_AT_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cat > "$PACK_STAGE/sysroot-manifest.json" <<EOF
{
  "schemaVersion": 1,
  "kind": "target-sysroot",
  "id": "$PACK_ID",
  "baseline": "$BASELINE",
  "distro": "$DISTRO",
  "target": {
    "os": "linux",
    "cpu": "$TARGET_CPU",
    "triplet": "$TARGET_TRIPLET"
  },
  "builtAtUtc": "$BUILT_AT_UTC",
  "paths": {
    "sysroot": "sysroot",
    "dynamicLinker": "$DYN_LINKER"
  }
}
EOF

# Collect upstream copyright notices where present inside extracted packages
{
    echo "Nikrun Linux Target Sysroot Pack ($PACK_ID)"
    echo "========================================================="
    echo ""
    echo "Target Triplet : $TARGET_TRIPLET"
    echo "Baseline       : $BASELINE ($DISTRO)"
    echo "Mirror         : $MIRROR_URL ($SUITE/$DEB_ARCH)"
    echo ""
    echo "Included Debian Packages:"
    while IFS=$'\t' read -r pkg ver fname sha256; do
        echo "- $pkg $ver ($fname, sha256=$sha256)"
    done < "$RESOLVED_LIST"
} > "$PACK_STAGE/licenses/THIRD-PARTY-NOTICES.txt"

for doc_pkg in libc6 libc6-dev libgcc-s1 libgcc-10-dev; do
    if [ -f "$EXTRACT_DIR/usr/share/doc/$doc_pkg/copyright" ]; then
        cp "$EXTRACT_DIR/usr/share/doc/$doc_pkg/copyright" "$PACK_STAGE/licenses/COPYRIGHT.${doc_pkg}.txt"
    fi
done

ZIP_PATH="$OUTPUT_DIR/$PACK_ID.zip"
rm -f "$ZIP_PATH"

python3 - "$PACK_STAGE" "$ZIP_PATH" <<'PYEOF'
import os, sys, zipfile

stage_dir, zip_path = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(zip_path, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
    for root, dirs, files in os.walk(stage_dir):
        dirs.sort()
        files.sort()
        for fname in files:
            full_path = os.path.join(root, fname)
            rel_path = os.path.relpath(full_path, stage_dir).replace('\\', '/')
            zinfo = zipfile.ZipInfo(rel_path)
            zinfo.external_attr = (0o100644 & 0xFFFF) << 16
            zinfo.compress_type = zipfile.ZIP_DEFLATED
            with open(full_path, 'rb') as f:
                zf.writestr(zinfo, f.read())
PYEOF

echo " [OK] Created Target Sysroot Pack: $ZIP_PATH"
