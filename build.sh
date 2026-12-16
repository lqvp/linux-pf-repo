#!/usr/bin/env bash
set -euo pipefail

REPO_NAME="linux-pf-custom"
ISA_LEVEL="${KBUILD_X86_64_ISA_LEVEL:-4}"

echo "==> Updating Arch container and installing build prerequisites..."
pacman -Syu --noconfirm --needed base-devel git sudo python clang lld llvm ccache

# Create unprivileged builder user for makepkg
if ! id -u builder &>/dev/null; then
  useradd -m builder
  echo "builder ALL=(ALL) NOPASSWD: ALL" >> /etc/sudoers
fi

# Speed up package compression in CI
sed -i 's/^COMPRESSZST=.*/COMPRESSZST=(zstd -c -T0 --fast -)/' /etc/makepkg.conf

BUILD_DIR="/tmp/build"
mkdir -p "${BUILD_DIR}"
chown -R builder:builder "${BUILD_DIR}"

echo "==> Cloning AUR linux-pf..."
su - builder -c "git clone --depth=1 https://aur.archlinux.org/linux-pf.git ${BUILD_DIR}/linux-pf"

cd "${BUILD_DIR}/linux-pf"

REV=$(grep -E '^_rev=' PKGBUILD | cut -d= -f2 | tr -d "\"'")
if [[ ! "${REV}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "ERROR: Expected a full pf-kernel commit in PKGBUILD"
  exit 1
fi
echo "==> Target pf-kernel commit: ${REV}"

# Capture upstream AUR version before appending local pkgrel suffix (for version.txt check)
AUR_VER=$(grep -E '^pkgver=' PKGBUILD | cut -d= -f2 | tr -d "\"'")
AUR_REL=$(grep -E '^pkgrel=' PKGBUILD | cut -d= -f2 | tr -d "\"'")
CUSTOM_REL_SUFFIX="1"

echo "==> Patching PKGBUILD (shallow git source + localmodconfig + Clang ThinLTO + DKMS deps)..."
python3 - <<'PY'
import re
from pathlib import Path

pkgbuild_path = Path("PKGBUILD")
text = pkgbuild_path.read_text()

# 1. Remove Codeberg archive URL (prone to HTTP 504 on large tarballs) and its SKIP checksum
text_new, n1 = re.subn(
    r"source=\(\s*https://codeberg\.org/pf-kernel/linux/archive/\$\{_rev\}\.tar\.gz\s+",
    "source=(",
    text,
    count=1,
)
text_new, n2 = re.subn(
    r"b2sums=\(\s*SKIP\s+",
    "b2sums=(",
    text_new,
    count=1,
)
if n1 != 1 or n2 != 1:
    raise SystemExit(f"ERROR: Failed to patch source/b2sums (n1={n1}, n2={n2})")

# 2. Inject localmodconfig after make olddefconfig and silence huge config diff
target = "\tmake olddefconfig"
replacement = (
    "\tmake olddefconfig\n"
    '\techo "Applying localmodconfig using /work/modprobed.db..."\n'
    '\t(set +o pipefail; yes "" | make LSMOD=/work/modprobed.db localmodconfig)\n'
    '\techo "Enabling Clang ThinLTO..."\n'
    '\tscripts/config --disable LTO_NONE --enable LTO_CLANG_THIN\n'
    '\tmake olddefconfig\n'
    '\techo "Regenerating auto.conf / autoconf.h from final .config..."\n'
    '\trm -rf include/config include/generated\n'
    '\tmake syncconfig\n'
    '\tgrep -q "^CONFIG_LTO_CLANG_THIN=y$" include/config/auto.conf || { echo "ERROR: LTO_CLANG_THIN not active in auto.conf"; exit 1; }\n'
    '\tgrep -q "^CONFIG_DEBUG_INFO_BTF=y$" include/config/auto.conf || { echo "ERROR: DEBUG_INFO_BTF disabled in auto.conf"; exit 1; }\n'
    '\tgrep -q "^CONFIG_SCHED_CLASS_EXT=y$" include/config/auto.conf || { echo "ERROR: SCHED_CLASS_EXT disabled in auto.conf"; exit 1; }\n'
    '\tMOD_COUNT=$(grep -c "=m$" include/config/auto.conf || true)\n'
    '\techo "Active modules in auto.conf: ${MOD_COUNT}"\n'
    '\tif [[ "${MOD_COUNT}" -gt 1000 ]]; then echo "ERROR: Too many modules (${MOD_COUNT}) in auto.conf"; exit 1; fi\n'
)
if target not in text_new:
    raise SystemExit("ERROR: Expected 'make olddefconfig' not found in PKGBUILD")

text_new = text_new.replace(target, replacement, 1)
text_new = text_new.replace("\tdiff -u ../config .config || :", "\t# diff suppressed after localmodconfig")
text_new = text_new.replace("ZSTD_CLEVEL=19", "ZSTD_CLEVEL=3")

# 3. Append custom local pkgrel suffix so pacman -Syu upgrades over stock AUR pkgrel
text_new, n_rel = re.subn(
    r"^(pkgrel=[^\n]+)$",
    r"\1.1",
    text_new,
    count=1,
    flags=re.MULTILINE,
)
if n_rel != 1:
    raise SystemExit(f"ERROR: Failed to bump pkgrel (n_rel={n_rel})")

# 4. Ensure linux-pf-headers depends on clang/lld/llvm so DKMS works on Clang-built kernels
hdr_old = "depends=(binutils glibc libelf libgcc openssl pahole xxhash zlib zstd)"
hdr_new = "depends=(binutils clang glibc libelf libgcc lld llvm openssl pahole xxhash zlib zstd)"
if hdr_old not in text_new:
    raise SystemExit("ERROR: Expected _package-headers depends line not found in PKGBUILD")
text_new = text_new.replace(hdr_old, hdr_new, 1)

pkgbuild_path.write_text(text_new)
PY

echo "==> Resulting source/b2sums and prepare():"
grep -E '^(source|b2sums)=' PKGBUILD
awk '/^prepare\(\)/,/^}/' PKGBUILD

MAJOR_MINOR=$(echo "${AUR_VER}" | grep -oE '^[0-9]+\.[0-9]+' || true)
OBJECT_CACHE=/work/.pf-kernel-objects
mkdir -p "${OBJECT_CACHE}"
chown -R builder:builder "${OBJECT_CACHE}"
echo "==> Preparing pf-kernel source..."
runuser -u builder -- bash -euo pipefail -s "${BUILD_DIR}" "${MAJOR_MINOR}" "${REV}" "${OBJECT_CACHE}" <<'FETCH_EOF'
  BUILD_DIR="$1"
  MAJOR_MINOR="$2"
  REV="$3"
  mkdir -p "${BUILD_DIR}/linux-pf/src/linux"
  cd "${BUILD_DIR}/linux-pf/src/linux"
  git init -q
  OBJECT_CACHE="$4"
  # The AUR version is only a cache hint. Require the exact PKGBUILD commit.
  if [[ -d "${OBJECT_CACHE}/pack" ]] && GIT_OBJECT_DIRECTORY="${OBJECT_CACHE}" git checkout -q --detach "${REV}"; then
    echo "==> Reused cached pf-kernel objects for ${REV}"
    rm -rf .git
    exit 0
  fi

  git remote add upstream https://github.com/torvalds/linux.git
  git remote add origin https://codeberg.org/pf-kernel/linux.git

  # Seed object store from fast GitHub mirror (vX.Y if released, else latest vX.Y-rc*)
  BASE_TAG=""
  if [[ -n "${MAJOR_MINOR}" ]]; then
    if git ls-remote --exit-code --tags upstream "refs/tags/v${MAJOR_MINOR}" >/dev/null 2>&1; then
      BASE_TAG="refs/tags/v${MAJOR_MINOR}"
    else
      BASE_TAG=$(git ls-remote --tags --sort=-v:refname upstream "refs/tags/v${MAJOR_MINOR}-rc*" 2>/dev/null | awk '!/\^\{\}$/ {print $2; exit}' || true)
    fi
  fi
  if [[ -n "${BASE_TAG}" ]]; then
    echo "==> Seeding base objects from GitHub torvalds/linux (${BASE_TAG})..."
    git fetch --depth=1 --no-tags upstream "${BASE_TAG}:${BASE_TAG}" || echo "WARNING: GitHub seed fetch failed; falling back to Codeberg"
  fi

  echo "==> Fetching pf-kernel delta from Codeberg (${REV})..."
  git fetch --depth=1 --no-tags origin "${REV}"
  git checkout -q --force --detach "${REV}"
  cp -rf .git/objects/. "${OBJECT_CACHE}/"
  rm -rf .git
FETCH_EOF
chmod -R a+rX "${OBJECT_CACHE}"

echo "==> Building linux-pf (KBUILD_X86_64_ISA_LEVEL=${ISA_LEVEL})..."
mkdir -p /work/.ccache
chown -R builder:builder /work/.ccache

su - builder -c "
  set -euo pipefail
  cd ${BUILD_DIR}/linux-pf
  export PATH=\"/usr/lib/ccache/bin:\$PATH\"
  export CCACHE_DIR=/work/.ccache
  export CCACHE_MAXSIZE=3G
  export CCACHE_COMPRESS=1
  export CCACHE_COMPRESSLEVEL=3
  export CCACHE_SLOPPINESS=random_seed,time_macros,include_file_mtime,include_file_ctime
  export SOURCE_DATE_EPOCH=0
  export LLVM=1
  export LLVM_IAS=1
  export KCFLAGS=\"-mtune=znver4\"
  export KBUILD_X86_64_ISA_LEVEL=${ISA_LEVEL}
  ccache --zero-stats
  makepkg -s --noconfirm
  echo '==> ccache statistics:'
  ccache -s
"
chmod -R a+rX /work/.ccache

echo "==> Collecting packages and generating pacman repository database..."
OUT_DIR="/work/out"
rm -rf "${OUT_DIR}"
mkdir -p "${OUT_DIR}"

cp "${BUILD_DIR}/linux-pf/"*.pkg.tar.zst "${OUT_DIR}/"

cd "${OUT_DIR}"
repo-add "${REPO_NAME}.db.tar.zst" *.pkg.tar.zst

# GitHub Releases does not preserve symlinks; replace with real copies
rm -f "${REPO_NAME}.db" "${REPO_NAME}.files"
cp "${REPO_NAME}.db.tar.zst" "${REPO_NAME}.db"
cp "${REPO_NAME}.files.tar.zst" "${REPO_NAME}.files"

# Record the upstream AUR version (without local pkgrel suffix) so scheduled CI does not loop
echo "${AUR_VER}-${AUR_REL}" > "${OUT_DIR}/version.txt"

ls -lh "${OUT_DIR}"
echo "==> Build completed: $(cat "${OUT_DIR}/version.txt")"
