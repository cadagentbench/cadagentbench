#!/bin/bash
# Build CalculiX 2.23 exactly as conda-forge does, but with SPOOLES' hash-table overflow fixed.
#
#   build_ccx.sh <install dir> [<env whose lib/ the binary loads from>]
#
# Installs <install dir>/ccx and prints its path on the last line. The second argument
# defaults to the active conda env ($CONDA_PREFIX); the binary's RPATH points at its lib/.
#
# Why (CalculiX dies of signal 11 on large meshes): conda-forge's calculix-2.23 links
# conda-forge's spooles-2.2.0 statically, and that SPOOLES computes the bucket of its
# two-key hash table (I2Ohash/src/util.c, I2Ohash_insert / _locate / _remove) as
#     loc = (loc1*loc2) % nlist
# in 32-bit int. loc1 and loc2 are keys modulo nlist, so once the table has more than
# 46340 buckets the product can exceed 2^31, wrap negative and index before the table.
# The table is sized by the number of fronts of the factorisation, which crosses 46340 at
# roughly 1.1 million equations (about 380 000 quadratic-tet nodes), and the solve then
# dies in FrontMtx_splitUpperMatrices -> I2Ohash_insert after the whole factorisation has
# run. Debian's libspooles (the calculix-ccx package) computes the product in 64 bits and
# never crashes. This script does the same:
#   - conda-forge's own spooles.a with only the I2Ohash_util.o member replaced by a build
#     of netlib's util.c whose three products are taken in long long, so every other
#     SPOOLES routine (the factorisation itself) is conda-forge's object code unchanged;
#   - CalculiX 2.23 compiled from the same tarball, patches, Makefile_MT and gcc/gfortran
#     14.4.0 as the conda-forge package.
# A deck whose table never exceeds 46340 buckets hashes to the same buckets as before, so
# its results are the same bytes as from the conda-forge binary.
#
# Needs conda (conda-forge reachable) and curl. Takes about three minutes.
#
# Sources: each download is taken from $CCX_SOURCE_DIR when it holds the file, then from the
# mirror $CCX_MIRROR when it is set (a gs:// or https:// base), then from its origin
# (dhondt.de, netlib.org, conda.anaconda.org), and every one is checked against its sha256
# whichever place it came from.
set -euo pipefail
DEST="${1:?usage: build_ccx.sh <install dir> [<runtime env prefix>]}"
RUNTIME_PREFIX="${2:-${CONDA_PREFIX:?activate a conda env or pass its prefix}}"
CONDA_SH="${CONDA_SH:-$(conda info --base 2>/dev/null || echo "$HOME/miniconda3")/etc/profile.d/conda.sh}"
CCX_URL=http://www.dhondt.de/ccx_2.23.src.tar.bz2
CCX_SHA=9c88385c10fb04f5dc6c4e98027a51bebdd8aee3920e05190d6c1dd08357d6e7
CF_CCX_URL=https://conda.anaconda.org/conda-forge/linux-64/calculix-2.23-pl5321h3af09bb_4.conda
CF_CCX_SHA=9ab036d29213e1531a2f6a29e722474c024b2bd2482739015096129ea5fee0e9
CF_SPOOLES_URL=https://conda.anaconda.org/conda-forge/linux-64/spooles-2.2.0-hb9d3cd8_1005.conda
CF_SPOOLES_SHA=ea0ae9081611e6e321b655cdcf002aa493d37e9559fa861ec34f57b5bd2253ab
SPOOLES_URL=https://www.netlib.org/linalg/spooles/spooles.2.2.tgz
SPOOLES_SHA=a84559a0e987a1e423055ef4fdf3035d55b65bbe4bf915efaa1a35bef7f8c5dd

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ccx-build.XXXXXX")"
trap '[ "${CCX_BUILD_KEEP:-0}" = 1 ] && echo "build_ccx: kept $WORK" >&2 || rm -rf "$WORK"' EXIT
cd "$WORK"
MIRROR="${CCX_MIRROR:-}"
from_mirror() {  # from_mirror <name>: copy <name> from the mirror, quietly failing
  [ -n "$MIRROR" ] || return 1
  case "$MIRROR" in
    gs://*) command -v gcloud > /dev/null && gcloud storage cp -q "$MIRROR/$1" "$1" > /dev/null 2>&1 ;;
    *) curl -sSfL --retry 2 -o "$1" "$MIRROR/$1" 2> /dev/null ;;
  esac
}
fetch() {  # fetch <url> <sha256>: the local copy, then the mirror, then the origin
  local name; name="$(basename "$1")"
  if [ -n "${CCX_SOURCE_DIR:-}" ] && [ -f "$CCX_SOURCE_DIR/$name" ]; then
    cp "$CCX_SOURCE_DIR/$name" "$name"
  elif ! { from_mirror "$name" && echo "$2  $name" | sha256sum -c --quiet 2> /dev/null; }; then
    curl -sSfL --retry 3 -o "$name" "$1"
  fi
  echo "$2  $name" | sha256sum -c --quiet
}
fetch "$CCX_URL" "$CCX_SHA"
fetch "$CF_CCX_URL" "$CF_CCX_SHA"
fetch "$CF_SPOOLES_URL" "$CF_SPOOLES_SHA"
fetch "$SPOOLES_URL" "$SPOOLES_SHA"

# shellcheck disable=SC1090
source "$CONDA_SH"
conda create -q -y -p "$WORK/env" --override-channels -c conda-forge \
  gcc_linux-64=14.4.0 gfortran_linux-64=14.4.0 sysroot_linux-64=2.17 make perl patchelf \
  "arpack=3.9.1=nompi*" "libblas=3.9.*=*netlib" "liblapack=3.9.*=*netlib" > conda.log
"$(conda info --base)/bin/python" - <<'EOF'
import conda_package_handling.api as api
api.extract("calculix-2.23-pl5321h3af09bb_4.conda", "cf_ccx")
api.extract("spooles-2.2.0-hb9d3cd8_1005.conda", "cf_spooles")
EOF

# SPOOLES: conda-forge's archive, one member rebuilt with the 64-bit bucket product.
mkdir spooles_src && tar xzf spooles.2.2.tgz -C spooles_src
sed -i 's/loc  = (loc1\*loc2) % hashtable->nlist ;/loc  = (int) (((long long) loc1 * loc2) % hashtable->nlist) ;/' \
  spooles_src/I2Ohash/src/util.c
[ "$(grep -c 'long long) loc1 \* loc2' spooles_src/I2Ohash/src/util.c)" = 3 ] \
  || { echo "build_ccx: the I2Ohash patch did not apply" >&2; exit 1; }
conda activate "$WORK/env"
mkdir -p spooles_lib
cp cf_spooles/lib/spooles.a spooles_lib/spooles.a
(cd spooles_src/I2Ohash/src && "$CC" -O -c util.c -o I2Ohash_util.o)
ar r spooles_lib/spooles.a spooles_src/I2Ohash/src/I2Ohash_util.o
ranlib spooles_lib/spooles.a

# CalculiX: conda-forge's recipe (build.sh) with the patched archive.
# The recipe's two Linux patches (avoid-ifport, fix-readnewmesh-return) are applied by hand:
# the first one's hunk header over-counts its lines, which rattler-build tolerates and
# GNU patch does not. Neither touches numerics (a Fortran rename() guard, a void return).
tar xjf ccx_2.23.src.tar.bz2
SRC="$(dirname "$(find . -path '*ccx_2.23/src/ccx_2.23.c' | head -1)")"
[ -n "$SRC" ] && [ "$SRC" != . ] || { echo "build_ccx: no ccx_2.23/src in the tarball" >&2; exit 1; }
"$(conda info --base)/bin/python" - "$SRC" <<'PYEOF'
import pathlib, sys
src = pathlib.Path(sys.argv[1])
move = src / "move.f"
text = move.read_text()
old_guard = "#if defined(__INTEL_COMPILER)\n      use ifport, only: rename\n#endif\n!\n"
old_if = "#if defined(__GFORTRAN__) || defined(__INTEL_COMPILER)\n!     use GNU extension or IFPORT library function\n"
new_if = "#if defined(__GFORTRAN__)\n!     use GNU extension rename()\n"
assert old_guard in text and old_if in text, "move.f is not the 2.23 text the recipe patches"
move.write_text(text.replace(old_guard, "", 1).replace(old_if, new_if, 1))
mesh = src / "readnewmesh.c"
text = mesh.read_text()
import re
text, n = re.subn(r"(\*ratiorfnp=ratiorfn;\s*)return NULL;", r"\1return;", text, count=1)
assert n == 1, "readnewmesh.c is not the 2.23 text the recipe patches"
mesh.write_text(text)
PYEOF
cd "$SRC"
cp "$WORK/cf_ccx/info/recipe/Makefile_MT" Makefile_MT
cp "$WORK/cf_ccx/info/recipe/date.pl" date.pl 2>/dev/null || true
export LDFLAGS="${LDFLAGS} -lrt"
export FFLAGS="${FFLAGS} ${LDFLAGS} -fallow-argument-mismatch"
make -s -f Makefile_MT SPOOLES_INCLUDE_DIR="$WORK/cf_spooles/include/spooles" \
  LIB_DIR="$WORK/env/lib" LIBS="$WORK/spooles_lib/spooles.a" VERSION=2.23 \
  -j"$(nproc)" > "$WORK/make.log" 2>&1 || { tail -40 "$WORK/make.log" >&2; exit 1; }
patchelf --set-rpath "$RUNTIME_PREFIX/lib" ccx_2.23_conda
conda deactivate
mkdir -p "$DEST"
install -m 0755 ccx_2.23_conda "$DEST/ccx.new"
mv -f "$DEST/ccx.new" "$DEST/ccx"
version="$("$DEST/ccx" -v 2>&1 || true)"   # ccx -v prints the version and exits 201
grep -q "Version 2.23" <<< "$version" || { echo "build_ccx: $DEST/ccx does not run" >&2; exit 1; }
echo "$DEST/ccx"
