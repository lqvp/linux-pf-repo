#!/usr/bin/env bash
set -euo pipefail

REPO_NAME="linux-pf-custom"
ISA_LEVEL="${KBUILD_X86_64_ISA_LEVEL:-4}"

echo "==> Updating Arch container and installing build prerequisites..."
pacman -Syu --noconfirm --needed base-devel git sudo python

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

echo "==> Injecting localmodconfig into PKGBUILD..."
python3 - <<'PY'
from pathlib import Path

pkgbuild_path = Path("PKGBUILD")
text = pkgbuild_path.read_text()

target = "\tmake olddefconfig"
replacement = (
    "\tmake olddefconfig\n"
    '\techo "Applying localmodconfig using /work/modprobed.db..."\n'
    '\t(set +o pipefail; yes "" | make LSMOD=/work/modprobed.db localmodconfig)\n'
)

if target not in text:
    raise SystemExit("ERROR: Expected 'make olddefconfig' not found in PKGBUILD")

text = text.replace(target, replacement, 1)
pkgbuild_path.write_text(text)
PY

echo "==> Resulting prepare() section:"
awk '/^prepare\(\)/,/^}/' PKGBUILD

echo "==> Building linux-pf (KBUILD_X86_64_ISA_LEVEL=${ISA_LEVEL})..."
su - builder -c "cd ${BUILD_DIR}/linux-pf && export KBUILD_X86_64_ISA_LEVEL=${ISA_LEVEL} && makepkg -s --noconfirm"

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
