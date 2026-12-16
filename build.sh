#!/usr/bin/env bash
set -euo pipefail

REPO_NAME="linux-pf-custom"
ISA_LEVEL="${KBUILD_X86_64_ISA_LEVEL:-4}"

echo "==> Updating Arch container and installing build prerequisites..."
pacman -Syu --noconfirm --needed base-devel git sudo python clang lld llvm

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
if [[ -z "${REV}" ]]; then
  echo "ERROR: Could not extract _rev from PKGBUILD"
  exit 1
fi
echo "==> Target pf-kernel commit: ${REV}"

echo "==> Patching PKGBUILD (shallow git source + localmodconfig)..."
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
)
if target not in text_new:
    raise SystemExit("ERROR: Expected 'make olddefconfig' not found in PKGBUILD")

text_new = text_new.replace(target, replacement, 1)
text_new = text_new.replace("\tdiff -u ../config .config || :", "\t# diff suppressed after localmodconfig")
text_new = text_new.replace("ZSTD_CLEVEL=19", "ZSTD_CLEVEL=3")

pkgbuild_path.write_text(text_new)
PY

echo "==> Resulting source/b2sums and prepare():"
grep -E '^(source|b2sums)=' PKGBUILD
awk '/^prepare\(\)/,/^}/' PKGBUILD

echo "==> Fetching pf-kernel source via shallow git fetch (avoiding Codeberg archive 504)..."
su - builder -c "
  set -euo pipefail
  mkdir -p ${BUILD_DIR}/linux-pf/src/linux
  cd ${BUILD_DIR}/linux-pf/src/linux
  git init -q
  git remote add origin https://codeberg.org/pf-kernel/linux.git
  git fetch --depth=1 origin ${REV}
  git checkout -q --detach FETCH_HEAD
  rm -rf .git
"

echo "==> Building linux-pf (KBUILD_X86_64_ISA_LEVEL=${ISA_LEVEL})..."
su - builder -c "cd ${BUILD_DIR}/linux-pf && export LLVM=1 LLVM_IAS=1 KCFLAGS=\"-mtune=znver4\" KBUILD_X86_64_ISA_LEVEL=${ISA_LEVEL} && makepkg -s --noconfirm"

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

# Record the built AUR version
AUR_VER=$(grep -E '^pkgver=' "${BUILD_DIR}/linux-pf/PKGBUILD" | cut -d= -f2 | tr -d "\"'")
AUR_REL=$(grep -E '^pkgrel=' "${BUILD_DIR}/linux-pf/PKGBUILD" | cut -d= -f2 | tr -d "\"'")
echo "${AUR_VER}-${AUR_REL}" > "${OUT_DIR}/version.txt"

ls -lh "${OUT_DIR}"
echo "==> Build completed: $(cat "${OUT_DIR}/version.txt")"
