#!/bin/bash
# Build a relocatable bundle of the SPOOLES-fixed CalculiX 2.23 (build_ccx.sh) with its exact
# runtime libraries, its sources and its licences.
#
#   build_ccx_bundle.sh <output dir> <conda environment file pinning the runtime>
#
# The environment file is a conda export (lines "  - <name>=<version>=<build>"); the runtime
# takes exactly its builds of arpack, libblas, liblapack, libopenblas, libgcc, libgfortran,
# libgfortran5, libgomp and _openmp_mutex. Writes <output dir>/ccx-<tag>-linux-x86_64.tar.xz,
# its .sha256, and sources/ (the source downloads, for a mirror). Install it with
# install_ccx.py. $CCX_MIRROR and $CCX_SOURCE_DIR are handed to build_ccx.sh.
#
# The bundle:
#   bin/ccx          CalculiX 2.23, SPOOLES' I2Ohash product in 64 bits, RPATH $ORIGIN/../lib
#   lib/             the shared objects it loads, from the pinned conda-forge builds (arpack,
#                    OpenBLAS, the gfortran, quadmath and gomp runtimes), so the eigen solves
#                    run the same BLAS wherever it is installed; setting OPENBLAS_CORETYPE for
#                    each solve then pins the kernels within it
#   source/          CalculiX's source tarball, netlib's SPOOLES 2.2, the SPOOLES patch,
#                    conda-forge's calculix and spooles packages (their recipes in info/recipe)
#                    and the build and install scripts: the corresponding source GPL-2 section
#                    3(a) asks to accompany the binary
#   licenses/        the licence texts of CalculiX (GPL-2) and of every bundled library, and
#                    NOTICE naming each library, its licence and where its source is
#   MANIFEST.json    the pins, the build, and the sha256 of every file
#
# The tarball is written deterministically (sorted names, mtime 0, owner 0) from the tree, but
# a rebuild compiles again, so it is a different artefact: build it once and pin its sha256.
set -euo pipefail
OUT="${1:?usage: build_ccx_bundle.sh <output dir> <conda environment file>}"
PINS_FILE="$(cd "$(dirname "${2:?usage: build_ccx_bundle.sh <output dir> <conda environment file>}")" && pwd)/$(basename "$2")"
HERE="$(cd "$(dirname "$0")" && pwd)"
TAG="${CCX_BUNDLE_TAG:-2.23-spooles64-1}"
NAME="ccx-$TAG-linux-x86_64"
CONDA_SH="${CONDA_SH:-$(conda info --base 2>/dev/null || echo "$HOME/miniconda3")/etc/profile.d/conda.sh}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ccx-bundle.XXXXXX")"
trap '[ "${CCX_BUILD_KEEP:-0}" = 1 ] && echo "build_ccx_bundle: kept $WORK" >&2 || rm -rf "$WORK"' EXIT

# The runtime: exactly the builds the environment file pins.
pins=()
for pkg in _openmp_mutex arpack libblas liblapack libopenblas libgcc libgfortran libgfortran5 libgomp; do
  pin="$(grep -E "^  - $pkg=" "$PINS_FILE" | sed 's/^  - //')"
  [ -n "$pin" ] || { echo "build_ccx_bundle: $pkg is not pinned in $(basename "$PINS_FILE")" >&2; exit 1; }
  pins+=("$pin")
done
# shellcheck disable=SC1090
source "$CONDA_SH"
conda create -q -y -p "$WORK/runtime" --override-channels -c conda-forge "${pins[@]}" > "$WORK/runtime.log"
conda create -q -y -p "$WORK/tools" --override-channels -c conda-forge patchelf > "$WORK/tools.log"
PATCHELF="$WORK/tools/bin/patchelf"
for pin in "${pins[@]}"; do  # the solver must not have swapped a build for another
  pkg="${pin%%=*}"; rest="${pin#*=}"; ver="${rest%%=*}"; bld="${rest#*=}"
  conda list -p "$WORK/runtime" --json | "$(conda info --base)/bin/python" -c "
import json, sys
have = {p['name']: (p['version'], p['build_string']) for p in json.load(sys.stdin)}
want = ('$ver', '$bld')
sys.exit(0 if have.get('$pkg') == want else f'build_ccx_bundle: $pkg is {have.get(\"$pkg\")}, pinned {want}')
"
done

# The binary, and the sources it was built from.
mkdir -p "$WORK/src"
CCX_BUILD_KEEP=0 CCX_SOURCE_DIR="${CCX_SOURCE_DIR:-}" TMPDIR="$WORK" \
  bash "$HERE/build_ccx.sh" "$WORK/stage/bin" "$WORK/runtime" > "$WORK/build.log" 2>&1 \
  || { tail -30 "$WORK/build.log" >&2; exit 1; }
STAGE="$WORK/stage"
mkdir -p "$STAGE/lib" "$STAGE/source" "$STAGE/licenses"

# lib/: the closure of what bin/ccx asks for (NEEDED, transitively) that the runtime prefix
# provides, each real file once under its own name with the sonames linked to it. OpenBLAS is
# one file behind libblas.so.3, liblapack.so.3 and libopenblas.so.0, as in the conda env.
"$(conda info --base)/bin/python" - "$STAGE/bin/ccx" "$WORK/runtime/lib" "$STAGE/lib" <<'PY'
import os, shutil, subprocess, sys
binary, runtime, dest = sys.argv[1:]
def needed(path):
    out = subprocess.run(["readelf", "-d", path], capture_output=True, text=True, check=True).stdout
    return [line.split("[", 1)[1].rstrip("]") for line in out.splitlines() if "(NEEDED)" in line]
queue, seen = [binary], set()
while queue:
    for soname in needed(queue.pop()):
        if soname in seen:
            continue
        seen.add(soname)
        source = os.path.join(runtime, soname)
        if not os.path.exists(source):
            continue  # glibc's own (libc, libm, librt, ...), taken from the system
        real = os.path.realpath(source)
        target = os.path.join(dest, os.path.basename(real))
        if not os.path.exists(target):
            shutil.copy2(real, target)
            queue.append(target)
        if soname != os.path.basename(real):
            os.symlink(os.path.basename(real), os.path.join(dest, soname))
PY
"$PATCHELF" --set-rpath '$ORIGIN/../lib' "$STAGE/bin/ccx"
find "$STAGE/lib" -type f -exec "$PATCHELF" --set-rpath '$ORIGIN' {} \;
chmod 0755 "$STAGE/bin/ccx"; find "$STAGE/lib" -type f -exec chmod 0644 {} \;
version="$(env -i PATH=/usr/bin:/bin "$STAGE/bin/ccx" -v 2>&1 || true)"  # exits 201
grep -q "Version 2.23" <<< "$version" \
  || { echo "build_ccx_bundle: the bundled ccx does not run on its own libraries" >&2; exit 1; }
# every library it loads that is not glibc's comes from lib/
stray="$(env -i PATH=/usr/bin:/bin ldd "$STAGE/bin/ccx" | awk '/=> \// {print $3}' \
  | grep -v "^$STAGE/bin/../lib/" | grep -vE '/(libc|libm|librt|libpthread|libdl|ld-linux-x86-64)\.so' || true)"
[ -z "$stray" ] || { echo "build_ccx_bundle: loads from outside the bundle: $stray" >&2; exit 1; }

# source/: what the binary was built from, fetched the way build_ccx.sh fetches it.
eval "$(grep -E '^(CCX|CF_CCX|CF_SPOOLES|SPOOLES)_(URL|SHA)=' "$HERE/build_ccx.sh")"
(
  cd "$STAGE/source"
  for pair in "$CCX_URL $CCX_SHA" "$SPOOLES_URL $SPOOLES_SHA" "$CF_CCX_URL $CF_CCX_SHA" "$CF_SPOOLES_URL $CF_SPOOLES_SHA"; do
    set -- $pair
    name="$(basename "$1")"
    if [ -n "${CCX_SOURCE_DIR:-}" ] && [ -f "$CCX_SOURCE_DIR/$name" ]; then cp "$CCX_SOURCE_DIR/$name" .
    else curl -sSfL --retry 3 -o "$name" "$1"; fi
    echo "$2  $name" | sha256sum -c --quiet
  done
  cp "$HERE/build_ccx.sh" "$HERE/build_ccx_bundle.sh" "$HERE/install_ccx.py" .
  cat > spooles-I2Ohash-64bit.patch <<'PATCH'
The bucket of SPOOLES' two-key hash table, taken in 64 bits (applied by build_ccx.sh with sed to
I2Ohash/src/util.c of netlib's spooles.2.2.tgz, in I2Ohash_insert, I2Ohash_locate and
I2Ohash_remove; only the object I2Ohash_util.o of conda-forge's spooles.a is replaced):

-loc  = (loc1*loc2) % hashtable->nlist ;
+loc  = (int) (((long long) loc1 * loc2) % hashtable->nlist) ;
PATCH
)

# licence_text <name> <url>: a licence text into licenses/, from $CCX_SOURCE_DIR or $CCX_MIRROR
# when either holds it, else from its URL.
licence_text() {
  if [ -n "${CCX_SOURCE_DIR:-}" ] && [ -f "$CCX_SOURCE_DIR/$1" ]; then cp "$CCX_SOURCE_DIR/$1" "$STAGE/licenses/$1"
  elif [ -n "${CCX_MIRROR:-}" ] && case "$CCX_MIRROR" in
      gs://*) gcloud storage cp -q "$CCX_MIRROR/$1" "$STAGE/licenses/$1" > /dev/null 2>&1 ;;
      *) curl -sSfL -o "$STAGE/licenses/$1" "$CCX_MIRROR/$1" 2> /dev/null ;;
    esac; then :
  else curl -sSfL --retry 3 -o "$STAGE/licenses/$1" "$2"; fi
}
# licenses/: CalculiX's COPYING from its tarball, and each conda package's own licence files.
tar xjf "$STAGE/source/ccx_2.23.src.tar.bz2" -C "$WORK" --wildcards '*/COPYING' 2>/dev/null || true
found="$(find "$WORK" -maxdepth 4 -path '*CalculiX*' -name COPYING | head -1)"
if [ -n "$found" ]; then cp "$found" "$STAGE/licenses/CalculiX-COPYING"
else licence_text GPL-2.0.txt https://www.gnu.org/licenses/old-licenses/gpl-2.0.txt; fi
for pin in "${pins[@]}"; do  # conda keeps each package's licence files in pkgs/<name>-<ver>-<build>
  pkg="${pin%%=*}"; rest="${pin#*=}"
  dir="$(conda info --base)/pkgs/$pkg-${rest%%=*}-${rest#*=}"
  if [ -d "$dir/info/licenses" ]; then
    mkdir -p "$STAGE/licenses/$pkg"; cp -r "$dir/info/licenses/." "$STAGE/licenses/$pkg/"
  fi
done
# the GCC runtime libraries (libgcc_s, libgfortran, libquadmath, libgomp) install theirs under
# share/licenses: the GCC Runtime Library Exception to the GPL-3, whose text goes beside it
cp -r "$WORK/runtime/share/licenses/." "$STAGE/licenses/" 2>/dev/null || true
ls "$STAGE"/licenses/*/RUNTIME.LIBRARY.EXCEPTION* > /dev/null \
  || { echo "build_ccx_bundle: the GCC runtime library exception is missing" >&2; exit 1; }
licence_text GPL-3.0.txt https://www.gnu.org/licenses/gpl-3.0.txt
# libquadmath is under the GNU Library GPL, version 2 or later (libquadmath/COPYING.LIB in GCC)
licence_text LGPL-2.1.txt https://www.gnu.org/licenses/old-licenses/lgpl-2.1.txt
pin_of() { for pin in "${pins[@]}"; do [ "${pin%%=*}" = "$1" ] && echo "$pin"; done; true; }
gcc_version="$(pin_of libgfortran5 | cut -d= -f2)"
arpack_version="$(pin_of arpack | cut -d= -f2)"
openblas_version="$(pin_of libopenblas | cut -d= -f2)"
cat > "$STAGE/licenses/NOTICE" <<NOTICE
What this bundle holds, under which licence, and where the source of each part is.

bin/ccx
  CalculiX CrunchiX 2.23, GNU GPL version 2 (licenses/GPL-2.0.txt). Its complete corresponding
  source is in source/: ccx_2.23.src.tar.bz2 (www.dhondt.de), conda-forge's recipe for it
  (source/calculix-2.23-*.conda, info/recipe) and build_ccx.sh, which builds it.
  It links SPOOLES 2.2 statically (public domain; source/spooles.2.2.tgz from netlib, with
  source/spooles-I2Ohash-64bit.patch applied to one routine, and conda-forge's build of the
  rest, source/spooles-2.2.0-*.conda).

lib/libarpack.so.2*
  arpack-ng $arpack_version (conda-forge $(pin_of arpack)), BSD 3-clause (licenses/arpack).
  Source: https://github.com/opencollab/arpack-ng/archive/refs/tags/$arpack_version.tar.gz

lib/libopenblasp-r$openblas_version.so (also libblas.so.3, liblapack.so.3)
  OpenBLAS $openblas_version (conda-forge $(pin_of libopenblas)), BSD 3-clause, with reference
  LAPACK inside it under its modified BSD licence (licenses/libopenblas).
  Source: https://github.com/OpenMathLib/OpenBLAS/archive/refs/tags/v$openblas_version.tar.gz

lib/libgfortran.so.5*, lib/libgcc_s.so.1, lib/libgomp.so.1*
  GCC $gcc_version runtime libraries (conda-forge $(pin_of libgfortran5), $(pin_of libgcc),
  $(pin_of libgomp)), GNU GPL version 3 or later with the GCC Runtime Library Exception 3.1
  (licenses/GPL-3.0.txt, licenses/gcc-libs, licenses/libgfortran).

lib/libquadmath.so.0*
  GCC $gcc_version libquadmath (conda-forge $(pin_of libgcc)), GNU Library General Public
  License version 2 or, at your option, any later version (licenses/LGPL-2.1.txt). It is a
  separate shared library: bin/ccx loads it by name from lib/, so it may be replaced by any
  compatible build.
  Source: libquadmath/ in https://ftp.gnu.org/gnu/gcc/gcc-$gcc_version/gcc-$gcc_version.tar.xz,
  built by conda-forge's ctng-compilers feedstock
  (https://github.com/conda-forge/ctng-compilers-feedstock).
NOTICE
# conda-forge's recipe (Makefile_MT, patches) is inside source/calculix-2.23-*.conda, info/recipe

# MANIFEST.json, then the tarball.
"$(conda info --base)/bin/python" - "$STAGE" "$TAG" "${pins[@]}" <<'PY'
import hashlib, json, os, subprocess, sys
stage, tag, pins = sys.argv[1], sys.argv[2], sys.argv[3:]
files = {}
for root, _, names in os.walk(stage):
    for name in sorted(names):
        path = os.path.join(root, name)
        files[os.path.relpath(path, stage)] = hashlib.sha256(open(path, "rb").read()).hexdigest()
header = open(os.path.join(stage, "bin", "ccx"), "rb").read()
version = subprocess.run([os.path.join(stage, "bin", "ccx"), "-v"], capture_output=True, text=True).stdout
json.dump(
    {
        "name": f"ccx-{tag}",
        "calculix": "2.23",
        "change": "SPOOLES I2Ohash bucket product in 64 bits (source/spooles-I2Ohash-64bit.patch)",
        "ccx_v": version.strip(),
        "openblas_coretype": "HASWELL: set OPENBLAS_CORETYPE=HASWELL for each solve",
        "runtime_pins": pins,
        "files": dict(sorted(files.items())),
    },
    open(os.path.join(stage, "MANIFEST.json"), "w"),
    indent=2,
)
PY
mkdir -p "$WORK/pack"
mv "$STAGE" "$WORK/pack/$NAME"
tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode='u+rwX,go+rX,go-w' -C "$WORK/pack" -cf - "$NAME" \
  | xz -9 -T1 > "$OUT/$NAME.tar.xz"
(cd "$OUT" && sha256sum "$NAME.tar.xz" > "$NAME.tar.xz.sha256")
mkdir -p "$OUT/sources"
cp "$WORK/pack/$NAME/source/"{ccx_2.23.src.tar.bz2,spooles.2.2.tgz,calculix-2.23-pl5321h3af09bb_4.conda,spooles-2.2.0-hb9d3cd8_1005.conda} "$OUT/sources/"
cp "$WORK/pack/$NAME/licenses/"{GPL-2.0.txt,GPL-3.0.txt,LGPL-2.1.txt} "$OUT/sources/"
cat "$OUT/$NAME.tar.xz.sha256"
echo "$OUT/$NAME.tar.xz"
