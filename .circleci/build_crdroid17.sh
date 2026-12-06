#!/usr/bin/env bash
set -euo pipefail

# CI builder (GitHub Actions ubuntu-24.04 6h limit, or CircleCI; 4 vCPU, 16 GiB RAM)
# Orchestrates clean crDroid 17 (Android 17) build for SM-J330F (j3y17lte).

META_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKDIR="${WORKDIR:-${HOME}/crdroid-17.0}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-${HOME}/artifacts}"
BUILD_VARIANT="${BUILD_VARIANT:-userdebug}"
BUILD_JOBS="${BUILD_JOBS:-4}"
SYNC_JOBS="${SYNC_JOBS:-6}"
CLEAN_DEBUG_SYMBOLS="${CLEAN_DEBUG_SYMBOLS:-true}"

show_disk() {
    echo "=== Disk usage ($1) ==="
    df -h / /mnt "${WORKDIR}" 2>/dev/null || df -h /
}

prep() {
    echo "=== Host specs ==="
    nproc
    free -h
    show_disk "initial"

    echo "[*] Purging heavy preinstalled packages before stopping services / deleting dirs..."
    while sudo fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/cache/apt/archives/lock >/dev/null 2>&1; do
        sleep 2
    done
    if command -v snap >/dev/null 2>&1; then
        for s in $(snap list 2>/dev/null | awk 'NR>1 && $1 != "snapd" {print $1}'); do
            sudo snap remove --purge "$s" 2>/dev/null || true
        done
    fi
    sudo dpkg --configure -a 2>/dev/null || true
    for pkg in google-cloud-cli azure-cli google-chrome-stable firefox; do
        if ! sudo apt-get purge -y "${pkg}" 2>/dev/null; then
            sudo rm -f "/var/lib/dpkg/info/${pkg}."* 2>/dev/null || true
            sudo dpkg --remove --force-remove-reinstreq "${pkg}" 2>/dev/null || true
        fi
    done
    sudo apt-get autoremove -y --purge 2>/dev/null || true

    echo "[*] Stopping heavy unused CI services..."
    sudo systemctl stop docker docker.socket containerd snapd snapd.socket 2>/dev/null || true

    echo "[*] Reclaiming preinstalled VM bloat from root SSD..."
    sudo docker system prune -af --volumes 2>/dev/null || true
    sudo rm -rf \
        /var/lib/docker/* \
        /var/lib/containerd/* \
        /var/lib/snapd/cache/* \
        /usr/share/dotnet \
        /usr/share/swift \
        /usr/local/lib/android \
        /usr/local/.ghcup \
        /usr/local/share/chromium \
        /opt/android* \
        /opt/ghc \
        /opt/hostedtoolcache \
        /opt/pipx* \
        /usr/lib/google-cloud-sdk \
        /usr/local/aws-cli \
        /usr/local/aws-sam-cli \
        /usr/local/julia* \
        /opt/google/chrome \
        "${HOME}/.pyenv" \
        "${HOME}/.nvm" \
        "${HOME}/.rbenv" \
        "${HOME}/.sdkman" \
        "${HOME}/.cache/"* \
        "${HOME}/.ccache" \
        /opt/circleci/.pyenv \
        /opt/circleci/.nvm \
        /opt/circleci/.rbenv \
        /usr/local/go \
        /usr/local/lib/node_modules \
        /usr/local/share/boost \
        /usr/local/share/powershell \
        /root/.cache/* || true

    sudo swapoff -a 2>/dev/null || true
    sudo rm -f /swapfile /swap.img /mnt/swapfile 2>/dev/null || true
    sudo journalctl --vacuum-time=1m 2>/dev/null || true

    mkdir -p "${WORKDIR}"
    local swap_file="${SWAP_FILE:-/swapfile}"
    local swap_dir swap_dev work_dev avail_gb swap_gb=0
    swap_dir="$(dirname "${swap_file}")"
    swap_dev="$(stat -c '%d' "${swap_dir}" 2>/dev/null || echo 1)"
    work_dev="$(stat -c '%d' "${WORKDIR}" 2>/dev/null || echo "${swap_dev}")"
    avail_gb="$(df -BG --output=avail "${swap_dir}" 2>/dev/null | awk 'NR==2{gsub(/[^0-9]/,"",$1); print $1+0}' || echo 0)"
    if [ "${swap_dev}" != "${work_dev}" ]; then
        if [ "${avail_gb}" -ge 30 ]; then
            swap_gb=14
        elif [ "${avail_gb}" -ge 20 ]; then
            swap_gb=8
        fi
    else
        if [ "${avail_gb}" -ge 125 ]; then
            swap_gb=14
        elif [ "${avail_gb}" -ge 105 ]; then
            swap_gb=10
        elif [ "${avail_gb}" -ge 90 ]; then
            swap_gb=6
        fi
    fi

    echo "[*] Configuring 14G zram (p=100) + ${swap_gb}G SSD backup swap at ${swap_file} (avail=${avail_gb}G, p=10)..."
    if sudo modprobe zram num_devices=1 2>/dev/null; then
        ZDEV="$(sudo zramctl --find --size 14G --algorithm zstd 2>/dev/null \
            || sudo zramctl --find --size 14G --algorithm lz4 2>/dev/null \
            || sudo zramctl --find --size 14G 2>/dev/null || true)"
        if [ -n "${ZDEV}" ]; then
            sudo mkswap "${ZDEV}" >/dev/null 2>&1 && sudo swapon -p 100 "${ZDEV}" 2>/dev/null || true
        fi
    fi
    if [ "${swap_gb}" -gt 0 ]; then
        for method in fallocate dd; do
            if [ "${method}" = "fallocate" ]; then
                sudo fallocate -l "${swap_gb}G" "${swap_file}" 2>/dev/null || continue
            else
                sudo dd if=/dev/zero of="${swap_file}" bs=1M count="$((swap_gb * 1024))" status=none 2>/dev/null || break
            fi
            if sudo chmod 600 "${swap_file}" && sudo mkswap "${swap_file}" >/dev/null 2>&1 && sudo swapon -p 10 "${swap_file}" 2>/dev/null; then
                break
            fi
            sudo rm -f "${swap_file}"
        done
    fi
    sudo sysctl -w vm.swappiness=100 vm.page-cluster=0 >/dev/null 2>&1 || true
    swapon --show || true
    free -h

    echo "[*] Installing AOSP / LineageOS / extract-utils build dependencies..."
    sudo apt-get update
    NCURSES_PKGS=(libncurses-dev)
    if apt-cache show libncurses5 >/dev/null 2>&1; then
        NCURSES_PKGS+=(libncurses5 libncurses5-dev lib32ncurses5-dev)
    else
        NCURSES_PKGS+=(libncurses6)
    fi
    sudo apt-get install -y --no-install-recommends \
        bc bison build-essential curl flex g++-multilib gcc-multilib \
        git git-lfs gnupg gperf imagemagick lib32readline-dev \
        lib32z1-dev libelf-dev liblz4-tool \
        libsdl1.2-dev libssl-dev libxml2 libxml2-utils lzop patchelf \
        pngcrush python-is-python3 python3 rsync schedtool squashfs-tools \
        unzip xsltproc zip zlib1g-dev "${NCURSES_PKGS[@]}"
    sudo apt-get purge -y ccache 2>/dev/null || true
    if ! ldconfig -p | grep -q 'libncurses\.so\.5'; then
        echo "[*] Installing Ubuntu 22.04 libtinfo5/libncurses5 compatibility libs..."
        TMP_DEB="$(mktemp -d)"
        (
            cd "${TMP_DEB}"
            POOL_URL="http://security.ubuntu.com/ubuntu/pool/universe/n/ncurses"
            IDX="$(curl -fsSL "${POOL_URL}/" || true)"
            TINFO_DEB="$(grep -oE 'libtinfo5_[^"]+amd64\.deb' <<<"${IDX}" | tail -n1 || true)"
            NCURSES_DEB="$(grep -oE 'libncurses5_[^"]+amd64\.deb' <<<"${IDX}" | tail -n1 || true)"
            if [ -n "${TINFO_DEB}" ] && [ -n "${NCURSES_DEB}" ]; then
                curl -fsSLO "${POOL_URL}/${TINFO_DEB}" && \
                curl -fsSLO "${POOL_URL}/${NCURSES_DEB}" && \
                sudo apt-get install -y --no-install-recommends "./${TINFO_DEB}" "./${NCURSES_DEB}"
            fi
        ) || true
        rm -rf "${TMP_DEB}"
    fi
    sudo apt-get clean
    sudo rm -rf /var/lib/apt/lists/*

    echo "[*] Installing repo tool..."
    mkdir -p "${HOME}/bin"
    curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "${HOME}/bin/repo"
    chmod a+x "${HOME}/bin/repo"
    git lfs install || true

    show_disk "after-prep"
    echo "=== Top OS dirs ==="
    sudo du -xh --max-depth=2 / 2>/dev/null | sort -rh | head -n 20 || true
}

sync_batch() {
    local desc="$1"
    shift
    [ "$#" -gt 0 ] || return 0
    echo "[*] Syncing ${desc} ($# projects, jobs=${SYNC_JOBS})..."
    if ! repo sync -c -j"${SYNC_JOBS}" --no-clone-bundle --no-tags --force-sync "$@"; then
        echo "[!] ${desc} hit transient error, retrying with -j4..."
        repo sync -c -j4 --no-clone-bundle --no-tags --force-sync "$@"
    fi
}

prune_prebuilts_git_and_bloat() {
    echo "[*] Pruning prebuilts .git/.repo packs + non-Linux binaries before syncing sources..."
    python3 - "${WORKDIR}" << 'PY'
import os, shutil, sys
from pathlib import Path

workdir = Path(sys.argv[1]).resolve()
prebuilts = workdir / "prebuilts"
obj_root_dir = workdir / ".repo" / "project-objects"
proj_root_dir = workdir / ".repo" / "projects"

# Collect object dirs referenced by non-prebuilts projects (if any already exist)
keep_objs = set()
if proj_root_dir.is_dir():
    for git_dir in proj_root_dir.rglob("*.git"):
        if not git_dir.is_dir():
            continue
        rel = git_dir.relative_to(proj_root_dir)
        if rel.parts and rel.parts[0] == "prebuilts":
            continue
        objs = git_dir / "objects"
        if objs.exists():
            keep_objs.add(objs.resolve())
        alt = objs / "info" / "alternates"
        if alt.is_file():
            for line in alt.read_text(errors="ignore").splitlines():
                raw = line.strip()
                if raw and not raw.startswith("#"):
                    p = Path(raw) if Path(raw).is_absolute() else (alt.parent.parent / raw)
                    if p.exists():
                        keep_objs.add(p.resolve())

removed_dirs = 0
if prebuilts.is_dir():
    for git_entry in prebuilts.rglob(".git"):
        try:
            gitdir = git_entry.resolve()
            targets = []
            objs = gitdir / "objects"
            if objs.is_symlink() and objs.exists():
                targets.append(objs.resolve())
            alt_file = objs / "info" / "alternates"
            if alt_file.is_file():
                for line in alt_file.read_text(errors="ignore").splitlines():
                    raw = line.strip()
                    if raw and not raw.startswith("#"):
                        p = Path(raw) if Path(raw).is_absolute() else (alt_file.parent.parent / raw)
                        if p.exists():
                            targets.append(p.resolve())

            for obj_dir in targets:
                # obj_dir is .../.repo/project-objects/<name>.git/objects
                repo_obj_git = obj_dir.parent
                if (
                    obj_dir not in keep_objs
                    and obj_root_dir in repo_obj_git.parents
                    and "prebuilts" in str(repo_obj_git)
                    and repo_obj_git.exists()
                ):
                    shutil.rmtree(repo_obj_git, ignore_errors=True)
                    removed_dirs += 1

            if proj_root_dir in gitdir.parents and gitdir.exists():
                shutil.rmtree(gitdir, ignore_errors=True)
            if git_entry.is_symlink() or git_entry.is_file():
                git_entry.unlink(missing_ok=True)
            elif git_entry.is_dir():
                shutil.rmtree(git_entry, ignore_errors=True)
        except Exception:
            pass
print(f"[*] Removed {removed_dirs} prebuilt .repo/project-objects pack stores.")
PY

    while IFS= read -r -d '' dir; do
        find "${dir}" -type f -size +256k \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    done < <(find "${WORKDIR}/prebuilts" -maxdepth 4 -type d \( -iname "*darwin*" -o -iname "*windows*" \) -print0 2>/dev/null || true)

    for extra in \
        "${WORKDIR}/prebuilts/remoteexecution-client" \
        "${WORKDIR}/prebuilts/android-emulator" \
        "${WORKDIR}/prebuilts/qemu-kernel" \
        "${WORKDIR}/prebuilts/abi-dumps" \
        "${WORKDIR}/prebuilts/clang/kernel"; do
        [ -d "${extra}" ] || continue
        find "${extra}" -type f -size +256k ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    done
}

sync_tree() {
    export PATH="${HOME}/bin:${PATH}"
    mkdir -p "${WORKDIR}" "${ARTIFACTS_DIR}"
    cd "${WORKDIR}"

    git config --global user.name "CircleCI Builder"
    git config --global user.email "circleci-builder@users.noreply.github.com"
    git config --global color.ui false

    echo "[*] Initializing crDroid 17.0 shallow manifest..."
    repo init -u https://github.com/crdroidandroid/android.git -b 17.0 --depth=1 --git-lfs --no-clone-bundle

    mkdir -p "${WORKDIR}/.repo/local_manifests"
    cp -f "${META_DIR}/local_manifests/j3y17lte_crdroid17.xml" \
        "${WORKDIR}/.repo/local_manifests/j3y17lte_crdroid17.xml"

    mapfile -t PREBUILT_PROJECTS < <(repo list -a -p | grep '^prebuilts/' || true)
    mapfile -t SOURCE_PROJECTS < <(repo list -a -p | grep -v '^prebuilts/' || true)

    sync_batch "prebuilts" "${PREBUILT_PROJECTS[@]}"
    show_disk "after-prebuilts-before-prune"
    prune_prebuilts_git_and_bloat
    show_disk "after-prebuilts-prune"

    sync_batch "source-tree" "${SOURCE_PROJECTS[@]}"
    show_disk "after-full-sync-before-prune"

    echo "[*] Applying Android 17 / Linux 3.18 compatibility patches (with Blueprint 16GB RAM limit)..."
    "${META_DIR}/patches/apply_patches.sh" "${WORKDIR}" --with-lowram-host

    if [ -f "${WORKDIR}/device/samsung/j3y17lte/crdroid_j3y17lte.mk" ] && \
       ! grep -q "PRODUCT_MINIMIZE_JAVA_DEBUG_INFO" "${WORKDIR}/device/samsung/j3y17lte/crdroid_j3y17lte.mk"; then
        echo "" >> "${WORKDIR}/device/samsung/j3y17lte/crdroid_j3y17lte.mk"
        echo "PRODUCT_MINIMIZE_JAVA_DEBUG_INFO := true" >> "${WORKDIR}/device/samsung/j3y17lte/crdroid_j3y17lte.mk"
    fi

    if [ ! -d "${WORKDIR}/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9" ]; then
        echo "[*] Cloning GCC 4.9 AArch64 kernel compiler..."
        mkdir -p "${WORKDIR}/prebuilts/gcc/linux-x86/aarch64"
        git clone --depth=1 -b lineage-19.1 \
            https://github.com/LineageOS/android_prebuilts_gcc_linux-x86_aarch64_aarch64-linux-android-4.9.git \
            "${WORKDIR}/prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9"
    fi

    echo "[*] Extracting SM-J330F Pie + 64-bit Mesa/Panfrost vendor tree..."
    (
        cd "${WORKDIR}/device/samsung/j3y17lte"
        PYTHONPATH="${WORKDIR}/tools/extract-utils${PYTHONPATH:+:${PYTHONPATH}}" ./extract-j3y17lte-all.sh
    )

    echo "[*] Pruning .repo, .git metadata, extract temp, and non-Linux prebuilt payloads..."
    rm -rf "${WORKDIR}/vendor/samsung/tmp"
    rm -rf "${WORKDIR}/.repo"
    find "${WORKDIR}" -maxdepth 6 -name ".git" -exec rm -rf {} + 2>/dev/null || true

    # Keep directory/file names & build metadata intact (0-byte stubs) so Soong glob/srcs checks never fail.
    local active_clang default_clang active_rust
    active_clang="$(python3 "${WORKDIR}/vendor/lineage/tools/get_clang_version.py" 2>/dev/null || true)"
    default_clang="$(awk -F'"' '/ClangDefaultVersion[[:space:]]*=/{print $2; exit}' "${WORKDIR}/build/soong/cc/config/global.go" 2>/dev/null || true)"
    active_rust="$(awk -F'"' '/RustDefaultVersion[[:space:]]*=/{print $2; exit}' "${WORKDIR}/build/soong/rust/config/global.go" 2>/dev/null || true)"
    echo "[*] Preserving host toolchains: clang=[${active_clang} ${default_clang}], rust=[${active_rust}]"

    if [ -n "${active_clang}" ] || [ -n "${default_clang}" ]; then
        if [ -d "${WORKDIR}/prebuilts/clang/host/linux-x86" ]; then
            for d in "${WORKDIR}/prebuilts/clang/host/linux-x86"/clang-*; do
                [ -d "${d}" ] || continue
                local b
                b="$(basename "${d}")"
                if [ "${b}" = "clang-stable" ] || [ "${b}" = "${active_clang}" ] || [ "${b}" = "${default_clang}" ]; then
                    continue
                fi
                find "${d}" -type f -size +256k ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
                    -exec truncate -s 0 {} + 2>/dev/null || true
            done
        fi
    fi

    if [ -n "${active_rust}" ] && [ -d "${WORKDIR}/prebuilts/rust/linux-x86" ]; then
        for d in "${WORKDIR}/prebuilts/rust/linux-x86"/[0-9]*; do
            [ -d "${d}" ] || continue
            [ "$(basename "${d}")" = "${active_rust}" ] && continue
            find "${d}" -type f -size +256k ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
                -exec truncate -s 0 {} + 2>/dev/null || true
        done
    fi

    if [ -d "${WORKDIR}/device/google" ]; then
        find "${WORKDIR}/device/google" -type f -size +256k ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi
    if [ -d "${WORKDIR}/cts" ]; then
        find "${WORKDIR}/cts" -type f -size +256k \( -name "*.mp4" -o -name "*.webm" -o -name "*.mkv" -o -name "*.avi" -o -name "*.yuv" \) \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi

    show_disk "after-prune"
}

upload_github_release() {
    local files=("$@")
    local build_num="${GITHUB_RUN_NUMBER:-${CIRCLE_BUILD_NUM:-manual}}"
    local tag="crdroid17-ci-${build_num}"
    local repo="${GITHUB_REPOSITORY:-${CIRCLE_PROJECT_USERNAME:-}/${CIRCLE_PROJECT_REPONAME:-}}"
    local sha="${GITHUB_SHA:-${CIRCLE_SHA1:-HEAD}}"
    local token="${GH_RELEASE_TOKEN:-${GITHUB_TOKEN:-}}"

    if [ -z "${token}" ] || [ -z "${repo}" ] || [ "${repo}" = "/" ] || [ "${#files[@]}" -eq 0 ]; then
        return 0
    fi

    echo "[*] Creating/updating GitHub Release ${tag} in ${repo}..."
    local resp release_id upload_url
    resp="$(curl -sSL -H "Authorization: Bearer ${token}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${repo}/releases/tags/${tag}" || true)"
    release_id="$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("id",""))' <<<"${resp}" 2>/dev/null || true)"

    if [ -z "${release_id}" ]; then
        resp="$(curl -fsSL -X POST \
            -H "Authorization: Bearer ${token}" \
            -H "Accept: application/vnd.github+json" \
            -d "{\"tag_name\":\"${tag}\",\"name\":\"crDroid 17 SM-J330F CI #${build_num}\",\"body\":\"Automated CI build from ${sha}.\",\"prerelease\":true}" \
            "https://api.github.com/repos/${repo}/releases")"
    fi

    upload_url="$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("upload_url","").split("{")[0])' <<<"${resp}" 2>/dev/null || true)"
    if [ -z "${upload_url}" ]; then
        echo "[!] Could not resolve GitHub Release upload_url; keeping CI artifacts only."
        return 0
    fi

    for f in "${files[@]}"; do
        [ -f "${f}" ] || continue
        local base
        base="$(basename "${f}")"
        echo "[*] Uploading ${base} to GitHub Release..."
        curl -fsSL -X POST \
            -H "Authorization: Bearer ${token}" \
            -H "Content-Type: application/octet-stream" \
            --data-binary "@${f}" \
            "${upload_url}?name=${base}" >/dev/null || echo "[!] Upload failed for ${base}"
    done
}

build_rom() {
    export PATH="${HOME}/bin:${PATH}"
    mkdir -p "${ARTIFACTS_DIR}"
    cd "${WORKDIR}"

    rm -rf "${HOME}/.ccache"
    unset USE_CCACHE CCACHE_DIR CCACHE_EXEC CCACHE_MAXSIZE || true
    export SKIP_ABI_CHECKS=true
    # Prefer C++ ninja over the Go siso daemon and avoid a low GOMEMLIMIT
    # soft cap that triggers continuous GC thrashing during Android 17 analysis.
    export SOONG_NINJA=ninja
    export SOONG_INCREMENTAL_ANALYSIS=false
    export GOGC=55
    unset GOMEMLIMIT || true
    if [ "${CLEAN_DEBUG_SYMBOLS}" = "true" ]; then
        export CLANG_DEFAULT_DEBUG_LEVEL=debug_level_0
    fi

    # Heartbeat avoids CircleCI 10m silence kills and records disk headroom over time.
    mkdir -p "${ARTIFACTS_DIR}"
    df -h "${WORKDIR}" > "${ARTIFACTS_DIR}/disk-history.log" 2>/dev/null || true
    (
        while true; do
            sleep 600
            line="[heartbeat $(date -u +%H:%M:%SZ)] $(df -h "${WORKDIR}" | awk 'NR==2{printf "used=%s avail=%s (%s)", $3, $4, $5}') $(free -m | awk '/Mem:/{printf "mem_used=%sM swap=", $3} /Swap:/{printf "%sM", $3}')"
            echo "${line}"
            echo "${line}" >> "${ARTIFACTS_DIR}/disk-history.log" 2>/dev/null || true
        done
    ) &
    HB_PID=$!
    trap 'kill "${HB_PID}" 2>/dev/null || true' EXIT

    show_disk "before-build"

    set +u
    source build/envsetup.sh
    export USE_THINLTO_CACHE=false
    breakfast j3y17lte "${BUILD_VARIANT}"
    echo "[*] Building lineage_j3y17lte-${BUILD_VARIANT} with -j${BUILD_JOBS} (CLANG_DEFAULT_DEBUG_LEVEL=${CLANG_DEFAULT_DEBUG_LEVEL:-default})..."
    mka bacon -j"${BUILD_JOBS}"
    set -u

    show_disk "after-build"

    local out_dir="${WORKDIR}/out/target/product/j3y17lte"
    local staged=()
    shopt -s nullglob
    for z in "${out_dir}"/crDroidAndroid-*.zip; do
        cp -v "${z}" "${ARTIFACTS_DIR}/"
        sha256sum "${ARTIFACTS_DIR}/$(basename "${z}")" > "${ARTIFACTS_DIR}/$(basename "${z}").sha256sum"
        staged+=("${ARTIFACTS_DIR}/$(basename "${z}")" "${ARTIFACTS_DIR}/$(basename "${z}").sha256sum")
    done
    shopt -u nullglob

    for img in boot.img recovery.img; do
        if [ -f "${out_dir}/${img}" ]; then
            cp -v "${out_dir}/${img}" "${ARTIFACTS_DIR}/"
            staged+=("${ARTIFACTS_DIR}/${img}")
        fi
    done

    if [ "${#staged[@]}" -eq 0 ]; then
        echo "[-] Build finished without producing crDroidAndroid-*.zip in ${out_dir}" >&2
        exit 1
    fi

    upload_github_release "${staged[@]}"
    echo "[+] Build & artifact staging completed cleanly!"
}

collect_logs() {
    mkdir -p "${ARTIFACTS_DIR}"
    {
        echo "Timestamp: $(date -u -Is)"
        df -h "${WORKDIR}" / 2>/dev/null || df -h /
        free -h
        ls -lh "${ARTIFACTS_DIR}" 2>/dev/null || true
    } > "${ARTIFACTS_DIR}/build-diagnostics.txt"

    if [ -f "${WORKDIR}/out/error.log" ]; then
        tail -n 400 "${WORKDIR}/out/error.log" > "${ARTIFACTS_DIR}/error-tail.log" || true
    fi
    if [ -f "${WORKDIR}/out/soong/siso_output" ]; then
        tail -n 300 "${WORKDIR}/out/soong/siso_output" > "${ARTIFACTS_DIR}/siso-output-tail.log" || true
    fi
    if [ -f "${WORKDIR}/out/soong/siso.INFO" ]; then
        tail -n 300 "${WORKDIR}/out/soong/siso.INFO" > "${ARTIFACTS_DIR}/siso-info-tail.log" || true
    fi
    if [ -f "${WORKDIR}/out/soong/siso_failed_commands.sh" ]; then
        cp -f "${WORKDIR}/out/soong/siso_failed_commands.sh" "${ARTIFACTS_DIR}/siso_failed_commands.sh" || true
    fi
}

case "${1:-}" in
    prep) prep ;;
    sync) sync_tree ;;
    build) build_rom ;;
    collect) collect_logs ;;
    *)
        echo "Usage: $0 {prep|sync|build|collect}" >&2
        exit 2
        ;;
esac
