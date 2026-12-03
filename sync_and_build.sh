#!/usr/bin/env bash
set -euo pipefail

# Free local crDroid 17.0 sync + build orchestrator for SM-J330F (j3y17lte)
# Reuses an existing Lineage/crDroid repo tree via --reference to minimize download & disk usage.

META_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKDIR="${WORKDIR:-/mnt/storage/crdroid-17.0}"
REF_DIR="${REF_DIR:-/home/rightcode/lineage-23.2}"
SYNC_JOBS="${SYNC_JOBS:-8}"
BUILD_JOBS="${BUILD_JOBS:-6}"

echo "[*] Target workspace : ${WORKDIR}"
echo "[*] Reference tree   : ${REF_DIR}"
df -h "$(dirname "${WORKDIR}")" || df -h /

mkdir -p "${WORKDIR}"
cd "${WORKDIR}"

REF_FLAG=()
if [ -d "${REF_DIR}/.repo" ]; then
    REF_FLAG=(--reference="${REF_DIR}")
else
    echo "[!] Reference tree ${REF_DIR}/.repo not found, syncing without reference."
fi

echo "[*] Initializing crDroid 17.0 manifest..."
repo init -u https://github.com/crdroidandroid/android.git -b 17.0 --depth=1 --git-lfs --no-clone-bundle "${REF_FLAG[@]}"

mkdir -p "${WORKDIR}/.repo/local_manifests"
cp -f "${META_DIR}/local_manifests/j3y17lte_crdroid17.xml" "${WORKDIR}/.repo/local_manifests/j3y17lte_crdroid17.xml"

echo "[*] Syncing crDroid 17.0 + j3y17lte sources (jobs=${SYNC_JOBS})..."
repo sync -c -j"${SYNC_JOBS}" --no-clone-bundle --no-tags --force-sync

echo "[*] Applying Android 17 Linux 3.18 compatibility patches..."
"${META_DIR}/patches/apply_patches.sh" "${WORKDIR}" --with-lowram-host

if [ ! -d "${WORKDIR}/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9" ]; then
    echo "[*] Cloning GCC 4.9 AArch64 kernel compiler..."
    mkdir -p "${WORKDIR}/prebuilts/gcc/linux-x86/aarch64"
    git clone --depth=1 -b lineage-19.1 \
        https://github.com/LineageOS/android_prebuilts_gcc_linux-x86_aarch64_aarch64-linux-android-4.9.git \
        "${WORKDIR}/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9"
fi

echo "[*] Preparing SM-J330F + 64-bit Mesa-Panfrost vendor tree..."
(
    cd "${WORKDIR}/device/samsung/j3y17lte"
    PYTHONPATH="${WORKDIR}/tools/extract-utils${PYTHONPATH:+:${PYTHONPATH}}" ./extract-j3y17lte-all.sh
)

echo "[*] Starting crDroid 17 build for j3y17lte..."
set +u
source build/envsetup.sh
lunch crdroid_j3y17lte-userdebug
mka bacon -j"${BUILD_JOBS}"
set -u
