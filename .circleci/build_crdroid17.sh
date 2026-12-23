#!/usr/bin/env bash
set -euo pipefail

# CI builder (GitHub Actions ubuntu-24.04 6h limit, or CircleCI; 4 vCPU, 16 GiB RAM)
# Orchestrates clean arm64-only crDroid 17 (Android 16 / Lineage 24.0) build for SM-J330F (j3y17lte).

META_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKDIR="${WORKDIR:-${HOME}/crdroid-17.0}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-${HOME}/artifacts}"
BUILD_VARIANT="${BUILD_VARIANT:-userdebug}"
BUILD_JOBS="${BUILD_JOBS:-4}"
SYNC_JOBS="${SYNC_JOBS:-6}"
CLEAN_DEBUG_SYMBOLS="${CLEAN_DEBUG_SYMBOLS:-true}"

ACTIVE_CLANG=""
DEFAULT_CLANG=""
RS_CLANG="clang-3289846"
RELEASE_CLANGS=""
ACTIVE_RUST=""

show_disk() {
    echo "=== Disk usage ($1) ==="
    df -h / /mnt "${WORKDIR}" 2>/dev/null || df -h /
}

prep() {
    echo "=== Host specs ==="
    nproc
    free -h
    show_disk "initial"

    echo "[*] Reclaiming preinstalled VM bloat safely..."
    while sudo fuser /var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/cache/apt/archives/lock >/dev/null 2>&1; do
        sleep 2
    done
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l dpkg --configure -a 2>/dev/null || true
    for pkg in google-cloud-cli azure-cli google-chrome-stable firefox; do
        if ! sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get purge -y "${pkg}" 2>/dev/null; then
            sudo rm -f "/var/lib/dpkg/info/${pkg}."* 2>/dev/null || true
            sudo dpkg --remove --force-remove-reinstreq "${pkg}" 2>/dev/null || true
        fi
    done
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get autoremove -y --purge 2>/dev/null || true

    echo "[*] Stopping heavy unused CI services..."
    sudo systemctl stop docker docker.socket containerd 2>/dev/null || true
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
        /usr/local/share/vcpkg \
        /usr/share/miniconda \
        /usr/lib/jvm \
        /usr/share/gradle* \
        /usr/share/kotlinc* \
        /opt/az \
        /opt/mssql-tools* \
        /opt/codeql* \
        /root/.rustup \
        /root/.cargo \
        "${HOME}/.rustup" \
        "${HOME}/.cargo" \
        /usr/lib/llvm-* \
        /usr/share/doc/* \
        /usr/share/man/* \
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
        if [ "${avail_gb}" -ge 35 ]; then
            swap_gb=18
        elif [ "${avail_gb}" -ge 28 ]; then
            swap_gb=14
        elif [ "${avail_gb}" -ge 20 ]; then
            swap_gb=10
        fi
    else
        if [ "${avail_gb}" -ge 100 ]; then
            swap_gb=16
        elif [ "${avail_gb}" -ge 85 ]; then
            swap_gb=14
        elif [ "${avail_gb}" -ge 70 ]; then
            swap_gb=10
        fi
    fi

    # Keep zram at 2G lz4 (~0.7G RAM compressed) so Go/Runner retain max physical RAM
    # while cold Blueprint/Soong pages spill cleanly to SSD /mnt/swapfile.
    echo "[*] Configuring 2G lz4 zram (p=100) + ${swap_gb}G SSD backup swap at ${swap_file} (avail=${avail_gb}G, p=10)..."
    if sudo modprobe zram num_devices=1 2>/dev/null; then
        ZDEV="$(sudo zramctl --find --size 2G --algorithm lz4 2>/dev/null \
            || sudo zramctl --find --size 2G --algorithm zstd 2>/dev/null \
            || sudo zramctl --find --size 2G 2>/dev/null || true)"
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
    sudo sysctl -w vm.swappiness=80 vm.page-cluster=0 vm.vfs_cache_pressure=200 vm.min_free_kbytes=196608 >/dev/null 2>&1 || true
    swapon --show || true
    free -h

    echo "[*] Installing AOSP / LineageOS / extract-utils build dependencies..."
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get update
    NCURSES_PKGS=(libncurses-dev)
    if apt-cache show libncurses5 >/dev/null 2>&1; then
        NCURSES_PKGS+=(libncurses5 libncurses5-dev lib32ncurses5-dev)
    else
        NCURSES_PKGS+=(libncurses6)
    fi
    sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y --no-install-recommends \
        bc bison build-essential ccache curl flex g++-multilib gcc-multilib \
        git git-lfs gnupg gperf imagemagick lib32readline-dev \
        lib32z1-dev libelf-dev liblz4-tool \
        libsdl1.2-dev libssl-dev libxml2 libxml2-utils lzop patchelf \
        pngcrush python-is-python3 python3 rclone rsync schedtool squashfs-tools \
        unzip xsltproc zip zlib1g-dev zstd "${NCURSES_PKGS[@]}"
    sudo apt-get clean
    sudo rm -rf /var/lib/apt/lists/*

    if ! command -v rclone >/dev/null 2>&1; then
        echo "[*] Installing rclone static binary..."
        mkdir -p "${HOME}/bin"
        curl -fsSL https://downloads.rclone.org/rclone-current-linux-amd64.zip -o /tmp/rclone.zip
        unzip -q -j /tmp/rclone.zip "*/rclone" -d "${HOME}/bin"
        chmod +x "${HOME}/bin/rclone"
        rm -f /tmp/rclone.zip
    fi

    echo "[*] Installing repo tool..."
    mkdir -p "${HOME}/bin"
    curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "${HOME}/bin/repo"
    chmod a+x "${HOME}/bin/repo"
    git lfs install || true

    show_disk "after-prep"
    du -d 2 -h /usr /opt /var /home 2>/dev/null | sort -hr | head -n 20 || true
    if setup_rclone; then
        rclone lsf "${RCLONE_REMOTE}${GDRIVE_FOLDER}/" --max-depth 1 2>&1 || echo "[!] Google Drive check failed (actions/cache fallback remains active)."
    fi
}

sync_batch() {
    local desc="$1"
    shift
    [ "$#" -gt 0 ] || return 0
    echo "[*] Syncing ${desc} ($# projects, jobs=${SYNC_JOBS})..."
    if ! repo sync -c -j"${SYNC_JOBS}" --no-clone-bundle --no-tags --force-sync "$@"; then
        echo "[!] ${desc} hit transient error, retrying with -j3..."
        repo sync -c -j3 --no-clone-bundle --no-tags --force-sync "$@"
    fi
}

detect_active_toolchains() {
    ACTIVE_CLANG="$(ANDROID_BUILD_TOP="${WORKDIR}" python3 "${WORKDIR}/build/soong/scripts/get_clang_version.py" 2>/dev/null || true)"
    DEFAULT_CLANG="$(awk -F'"' '/ClangDefaultVersion[[:space:]]*=/{print $2; exit}' "${WORKDIR}/build/soong/cc/config/global.go" 2>/dev/null || true)"
    RS_CLANG="$(awk -F'"' '/"RSClangVersion",[[:space:]]*"/{print $4; exit}' "${WORKDIR}/build/soong/cc/config/global.go" 2>/dev/null || echo "clang-3289846")"
    TARGET_REL="$(awk -F'=' '/^aosp_target_release=/{print $2; exit}' "${WORKDIR}/vendor/lineage/vars/aosp_target_release" 2>/dev/null || true)"
    RELEASE_CLANGS=""
    ENABLE_TOT_CRONET=""

    eval "$(python3 - "${WORKDIR}" "${TARGET_REL}" << 'PY' || true
import os, re, shlex, sys
from pathlib import Path

workdir = Path(sys.argv[1])
target_rel = sys.argv[2].strip()

cfg_roots = [workdir / "vendor" / "lineage" / "release", workdir / "build" / "release"]

def find_chain(rel):
    if not rel:
        return []
    seen = []
    queue = [rel]
    while queue:
        cur = queue.pop(0)
        if cur in seen:
            continue
        seen.append(cur)
        for root in cfg_roots:
            p = root / "release_configs" / f"{cur}.textproto"
            if p.is_file():
                for m in re.finditer(r'inherits:\s*"([^"]+)"', p.read_text(errors="ignore")):
                    parent = m.group(1).strip()
                    if parent and parent not in seen:
                        queue.append(parent)
    return seen

def read_flag(chain, flag_name):
    for rel in chain:
        for root in cfg_roots:
            p = root / "flag_values" / rel / f"{flag_name}.textproto"
            if p.is_file():
                return p.read_text(errors="ignore")
    return ""

chain = find_chain(target_rel)
clang_txt = read_flag(chain, "RELEASE_BUILD_CLANG_VERSION")
if not clang_txt and not target_rel:
    clang_txt = read_flag(["trunk_staging"], "RELEASE_BUILD_CLANG_VERSION")
rel_clangs = " ".join(sorted(set(re.findall(r"clang-r[0-9a-zA-Z]+", clang_txt))))

cronet_txt = read_flag(chain, "RELEASE_ENABLE_TOT_CRONET")
tot_cronet = ""
if "bool_value: true" in cronet_txt:
    tot_cronet = "true"
elif cronet_txt:
    tot_cronet = "false"
elif chain:
    # RELEASE_ENABLE_TOT_CRONET declaration defaults to false unless explicitly enabled in chain.
    decl = workdir / "build" / "release" / "flag_declarations" / "RELEASE_ENABLE_TOT_CRONET.textproto"
    if decl.is_file():
        tot_cronet = "false"

print(f"RELEASE_CLANGS={shlex.quote(rel_clangs)}")
print(f"ENABLE_TOT_CRONET={shlex.quote(tot_cronet)}")
print(f"REL_CHAIN={shlex.quote('->'.join(chain))}")
PY
)"
    ACTIVE_RUST="$(awk -F'"' '/RustDefaultVersion[[:space:]]*=/{print $2; exit}' "${WORKDIR}/build/soong/rust/config/global.go" 2>/dev/null || true)"
    echo "[*] Active toolchains: target_release=[${TARGET_REL:-unknown} (${REL_CHAIN:-direct})] clang=[${ACTIVE_CLANG} ${DEFAULT_CLANG} rs=${RS_CLANG} rel=(${RELEASE_CLANGS})], rust=[${ACTIVE_RUST}], tot_cronet=[${ENABLE_TOT_CRONET:-unknown}]"
}

truncate_payload_dir() {
    local min_size="$1"
    shift
    local d
    for d in "$@"; do
        [ -d "${d}" ] || continue
        find "${d}" -type f -size "${min_size}" \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.bp.auto" ! -name "*.mk" ! -name "*.json" \
            ! -name "*.aconfig" ! -name "*.bzl" ! -name "BUILD*" ! -name "AndroidManifest.xml" \
            ! -name "*.aidl" ! -name "*.proto" ! -name "*.hal" ! -name "*.sysprop" \
            ! -name "NOTICE*" ! -name "LICENSE*" ! -name "OWNERS" ! -name "TEST_MAPPING" ! -name "*.spdx*" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    done
}

prune_unused_toolchains() {
    local clang_dir="${WORKDIR}/prebuilts/clang/host/linux-x86"
    if [ -d "${clang_dir}" ] && { [ -n "${ACTIVE_CLANG}" ] || [ -n "${DEFAULT_CLANG}" ]; }; then
        local keep_found=false
        for c in "${ACTIVE_CLANG}" "${DEFAULT_CLANG}"; do
            [ -n "${c}" ] && [ -d "${clang_dir}/${c}" ] && keep_found=true
        done
        if [ "${keep_found}" = "true" ]; then
            for d in "${clang_dir}"/clang-*; do
                [ -d "${d}" ] || continue
                local b keep=false
                b="$(basename "${d}")"
                if [ "${b}" = "clang-stable" ] || [ "${b}" = "${ACTIVE_CLANG}" ] || [ "${b}" = "${DEFAULT_CLANG}" ] || [ "${b}" = "${RS_CLANG}" ]; then
                    keep=true
                elif [ -n "${RELEASE_CLANGS}" ] && grep -qw "${b}" <<<"${RELEASE_CLANGS}"; then
                    keep=true
                fi
                if [ "${keep}" != "true" ]; then
                    echo "[*] Pruning unused clang toolchain ${b}..."
                    truncate_payload_dir "+64k" "${d}"
                else
                    # Keep compilers/linkers/sanitizers; strip unused IDE/bolt/debugger binaries & non-arm/arm64/x86_64 target runtimes.
                    if [ -d "${d}/bin" ]; then
                        find "${d}/bin" -type f \
                            \( -name "clangd" -o -name "clang-check" -o -name "llvm-bolt" -o -name "dsymutil" \
                               -o -name "llvm-dwp" -o -name "llvm-cfi-verify" -o -name "sancov" -o -name "llvm-ml" -o -name "*lldb*" \) \
                            -exec truncate -s 0 {} + 2>/dev/null || true
                    fi
                    find "${d}" -type f -size +16k \
                        \( -path "*/riscv64/*" -o -path "*/x86_64-w64-windows-gnu/*" \
                           -o -path "*/platform_hwasan/*" -o -path "*/ndk_hwasan/*" \
                           -o -path "*/android_libc++/platform/i386/*" -o -path "*/android_libc++/ndk/i386/*" \
                           -o -path "*/android_libc++/platform_noexcept/i386/*" -o -path "*/runtimes_ndk_cxx/i386/*" \
                           -o -path "*/lib/clang/*/lib/fuchsia*" -o -iname "*darwin*" -o -iname "*windows*" \) \
                        ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
                        -exec truncate -s 0 {} + 2>/dev/null || true
                fi
            done
        fi
    fi

    for rust_root in "${WORKDIR}/prebuilts/rust" "${WORKDIR}/prebuilts/rust-toolchain"; do
        [ -d "${rust_root}" ] || continue
        if [ -n "${ACTIVE_RUST}" ] && [ -d "${rust_root}/linux-x86/${ACTIVE_RUST}" ]; then
            for host_rust in "${rust_root}/linux-x86" "${rust_root}/linux-musl-x86"; do
                [ -d "${host_rust}" ] || continue
                for d in "${host_rust}"/[0-9]*; do
                    [ -d "${d}" ] || continue
                    if [ "$(basename "${d}")" != "${ACTIVE_RUST}" ]; then
                        truncate_payload_dir "+4k" "${d}"
                    fi
                done
            done
        fi
        while IFS= read -r -d '' rlib_dir; do
            for tdir in "${rlib_dir}"/*; do
                [ -d "${tdir}" ] || continue
                case "$(basename "${tdir}")" in
                    x86_64-unknown-linux-gnu|x86_64-unknown-linux-musl|aarch64-linux-android|armv7-linux-androideabi|etc|src)
                        continue ;;
                    *)
                        truncate_payload_dir "+4k" "${tdir}" ;;
                esac
            done
        done < <(find "${rust_root}" -maxdepth 5 -type d -name "rustlib" -print0 2>/dev/null || true)
    done
}

prune_git_for_unpatched_repos() {
    echo "[*] Pruning .git & .repo/project-objects for already-synced unpatched repos..."
    mkdir -p "${ARTIFACTS_DIR}"
    python3 - "${WORKDIR}" "${ARTIFACTS_DIR}/repo-revs.json" << 'PY'
import json, os, shutil, subprocess, sys
from pathlib import Path

workdir = Path(sys.argv[1]).resolve()
revs_path = Path(sys.argv[2])
repo_revs = {}
if revs_path.is_file():
    try:
        repo_revs = json.loads(revs_path.read_text())
    except Exception:
        repo_revs = {}
keep_git_repos = {
    "build/soong",
    "build/blueprint",
    "build/release",
    "device/lineage/sepolicy",
    "frameworks/base",
    "frameworks/native",
    "packages/apps/Settings",
    "packages/modules/Connectivity",
    "packages/modules/DnsResolver",
    "packages/modules/UprobeStats",
    "system/bpf",
    "system/netd",
    "vendor/lineage",
}

proj_root = workdir / ".repo" / "projects"
obj_root = workdir / ".repo" / "project-objects"

removed_work_git = 0
if proj_root.is_dir():
    for git_dir in list(proj_root.rglob("*.git")):
        if not git_dir.is_dir():
            continue
        rel = str(git_dir.relative_to(proj_root))
        if not rel.endswith(".git"):
            continue
        proj_rel = rel[:-4]
        if proj_rel in keep_git_repos:
            continue
        wt_git = workdir / proj_rel / ".git"
        try:
            rev = subprocess.check_output(
                ["git", "--git-dir", str(git_dir), "rev-parse", "HEAD"],
                stderr=subprocess.DEVNULL, text=True
            ).strip()
            if rev:
                repo_revs[proj_rel] = rev
        except Exception:
            pass
        if wt_git.is_symlink() or wt_git.is_file():
            wt_git.unlink(missing_ok=True)
            removed_work_git += 1
        elif wt_git.is_dir():
            shutil.rmtree(wt_git, ignore_errors=True)
            removed_work_git += 1
        shutil.rmtree(git_dir, ignore_errors=True)

# Only keep object stores still referenced by remaining kept .repo/projects entries.
keep_objs = set()
if proj_root.is_dir():
    for git_dir in proj_root.rglob("*.git"):
        if not git_dir.is_dir():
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

removed_obj_stores = 0
if obj_root.is_dir():
    for objs_dir in list(obj_root.rglob("objects")):
        if objs_dir.is_dir() and objs_dir.parent.name.endswith(".git"):
            if objs_dir.resolve() not in keep_objs:
                shutil.rmtree(objs_dir.parent, ignore_errors=True)
                removed_obj_stores += 1

revs_path.write_text(json.dumps(repo_revs, sort_keys=True))
print(f"[*] Pruned {removed_work_git} repo .git links and {removed_obj_stores} .repo/project-objects stores (recorded {len(repo_revs)} HEAD revisions).")
PY
}

prune_prebuilts_bloat() {
    prune_git_for_unpatched_repos
    prune_unused_toolchains

    while IFS= read -r -d '' dir; do
        truncate_payload_dir "+16k" "${dir}"
    done < <(find "${WORKDIR}/prebuilts" -maxdepth 6 -type d \( -iname "*darwin*" -o -iname "*windows*" \) -print0 2>/dev/null || true)

    truncate_payload_dir "+16k" \
        "${WORKDIR}/prebuilts/remoteexecution-client" \
        "${WORKDIR}/prebuilts/android-emulator" \
        "${WORKDIR}/prebuilts/qemu-kernel" \
        "${WORKDIR}/prebuilts/clang/kernel" \
        "${WORKDIR}/prebuilts/asuite" \
        "${WORKDIR}/prebuilts/build-tools/linux-arm64" \
        "${WORKDIR}/prebuilts/rust-toolchain/linux-arm64" \
        "${WORKDIR}/prebuilts/gcc/linux-x86/x86" \
        "${WORKDIR}/prebuilts/gcc/linux-x86/riscv64"

    # Historical module_sdk snapshots without Android.bp (e.g. art/1..20) are unused when building from source.
    for mod_dir in "${WORKDIR}/prebuilts/module_sdk"/*/[0-9]*; do
        [ -d "${mod_dir}" ] || continue
        if [ -f "${mod_dir}/Android.bp" ] || [ -f "${mod_dir}/Android.mk" ]; then
            continue
        fi
        truncate_payload_dir "+8k" "${mod_dir}"
    done

    # SKIP_ABI_CHECKS=true never consumes .lsdump ABI snapshots (mostly <256 KB, ~4 GiB total).
    truncate_payload_dir "+4k" \
        "${WORKDIR}/prebuilts/abi-dumps" \
        "${WORKDIR}/prebuilts/misc/common/robolectric" \
        "${WORKDIR}/prebuilts/misc/common/robolectric-native-prebuilt"

    # Keep arm + arm64 VNDK snapshots (device defines TARGET_2ND_ARCH=arm compat shims); truncate x86/riscv64 only.
    if [ -d "${WORKDIR}/prebuilts/vndk" ]; then
        find "${WORKDIR}/prebuilts/vndk" -type f -size +4k \
            \( -path "*/x86/*" -o -path "*/x86_64/*" -o -path "*/riscv64/*" \) \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi
    if [ -d "${WORKDIR}/prebuilts/clang/host/linux-x86" ]; then
        find "${WORKDIR}/prebuilts/clang/host/linux-x86" -type f -size +1M \
            \( -name "*lldb*" \) -exec truncate -s 0 {} + 2>/dev/null || true
    fi
}

prune_heavy_media_payloads() {
    # Non-product test suites (preserve cts/libs such as jsonlib used by protologtool), OpenCL, and Cuttlefish payloads.
    truncate_payload_dir "+512c" \
        "${WORKDIR}/cts/hostsidetests" \
        "${WORKDIR}/cts/tests" \
        "${WORKDIR}/cts/apps" \
        "${WORKDIR}/external/opencl" \
        "${WORKDIR}/external/deqp" \
        "${WORKDIR}/external/google-cloud-java" \
        "${WORKDIR}/tools/dexter/testdata" \
        "${WORKDIR}/tools/deviceinfra/prebuilts"

    # Preserve arm64 6.6/6.12/mainline GKI kernels used by com.android.virt (Microdroid APEX);
    # prune x86/x86_64/6.1/trusty emulator kernel payloads cleanly.
    if [ -d "${WORKDIR}/kernel/prebuilts" ]; then
        truncate_payload_dir "+512c" \
            "${WORKDIR}/kernel/prebuilts/6.1" \
            "${WORKDIR}/kernel/prebuilts/common-modules/virtual-device/6.1" \
            "${WORKDIR}/kernel/prebuilts/common-modules/trusty"
        find "${WORKDIR}/kernel/prebuilts" -type f -size +512c \
            \( -path "*/x86/*" -o -path "*/x86_64/*" -o -path "*/x86-64/*" \) \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi

    truncate_payload_dir "+8k" \
        "${WORKDIR}/device/google" \
        "${WORKDIR}/external/swiftshader/tests" \
        "${WORKDIR}/external/robolectric" \
        "${WORKDIR}/external/leakcanary2" \
        "${WORKDIR}/external/aws-sdk-java-v2" \
        "${WORKDIR}/external/sdv" \
        "${WORKDIR}/external/autotest" \
        "${WORKDIR}/external/wpt" \
        "${WORKDIR}/external/v8/test" \
        "${WORKDIR}/external/llvm/test" \
        "${WORKDIR}/external/icu/icu4c/source/test" \
        "${WORKDIR}/external/icu/icu4j/main/tests" \
        "${WORKDIR}/external/angle/src/tests" \
        "${WORKDIR}/external/skia/tests" \
        "${WORKDIR}/test/mlts"

    if [ "${ENABLE_TOT_CRONET:-}" = "true" ] && [ -d "${WORKDIR}/external/cronet/stable" ]; then
        truncate_payload_dir "+512c" "${WORKDIR}/external/cronet/stable"
    elif [ "${ENABLE_TOT_CRONET:-}" = "false" ] && [ -d "${WORKDIR}/external/cronet/tot" ]; then
        truncate_payload_dir "+512c" "${WORKDIR}/external/cronet/tot"
    fi

    if [ -d "${WORKDIR}/external/chromium-webview/prebuilt" ]; then
        find "${WORKDIR}/external/chromium-webview/prebuilt" -type f -size +1M \
            \( -path "*/x86/*" -o -path "*/x86_64/*" -o -path "*/riscv64/*" \) \
            ! -name "Android.*" ! -name "*.bp" ! -name "*.mk" ! -name "*.json" \
            -exec truncate -s 0 {} + 2>/dev/null || true
    fi
}

generate_source_root_excludes() {
    local product_mk="${WORKDIR}/device/samsung/j3y17lte/crdroid_j3y17lte.mk"
    [ -f "${product_mk}" ] || return 0
    if grep -q "PRODUCT_SOURCE_ROOT_DIRS" "${product_mk}"; then
        return 0
    fi
    echo "[*] Computing zero-reference test/OEM Android.bp exclusions for PRODUCT_SOURCE_ROOT_DIRS..."
    python3 - "${WORKDIR}" "${product_mk}" <<'PYEOF'
import os, re, sys

top, product_mk = sys.argv[1], sys.argv[2]
cand_prefixes = (
    "cts/tests/", "cts/hostsidetests/", "cts/apps/", "cts/suite/",
    "device/google/", "external/deqp/",
    "external/autotest/", "external/wpt/", "test/mlts/",
    "test/vts/", "test/vts-testcase/", "prebuilts/abi-dumps/",
)

def get_group(rel_p):
    for pfx in cand_prefixes:
        if rel_p.startswith(pfx):
            parts = rel_p.split("/")
            if pfx in ("cts/tests/", "cts/hostsidetests/", "cts/apps/", "cts/suite/", "device/google/", "test/vts-testcase/"):
                return "/".join(parts[:3]) + "/" if len(parts) >= 4 else None
            return pfx
    return None

comment_re = re.compile(r'("(?:\\.|[^"\\])*")|//[^\n]*|/\*.*?\*/', re.S)
name_re = re.compile(r"\bname\s*:\s*\"([^\"]+)\"")
str_re = re.compile(r"\"([^\"]+)\"")
vis_re = re.compile(r"visibility\s*:\s*\[[^\]]*\]", re.S)
name_line_re = re.compile(r"^[ \t]*name\s*:\s*\"[^\"]+\"", re.M)
tok_re = re.compile(r"[A-Za-z0-9_.:-]+")

bp_files, mk_files = [], []
for r, ds, fs in os.walk(top):
    rel_r = os.path.relpath(r, top)
    if rel_r in ("out", ".repo", ".git") or rel_r.startswith(("out/", ".repo/", ".git/", "kernel/")):
        ds[:] = []
        continue
    for f in fs:
        if f == "Android.bp":
            bp_files.append(os.path.join(rel_r, f) if rel_r != "." else f)
        elif f == "Android.mk" or f.endswith(".mk"):
            mk_files.append(os.path.join(rel_r, f) if rel_r != "." else f)

non_cand_refs = set()
for rel_p in mk_files:
    if get_group(rel_p):
        continue
    with open(os.path.join(top, rel_p), "r", errors="ignore") as fp:
        non_cand_refs.update(tok_re.findall(fp.read()))

grp_defs, grp_bps, grp_out = {}, {}, {}
for rel_p in bp_files:
    with open(os.path.join(top, rel_p), "r", errors="ignore") as fp:
        txt = comment_re.sub(lambda m: m.group(1) or " ", fp.read())
    gk = get_group(rel_p)
    txt_refs = name_line_re.sub(" ", vis_re.sub(" ", txt))
    refs = set()
    for m in str_re.finditer(txt_refs):
        raw = m.group(1)
        if not raw:
            continue
        mod = raw.split(":")[-1]
        if mod:
            refs.add(mod)
        if raw.startswith("//"):
            dir_part = raw[2:].split(":")[0].strip("/") + "/"
            for pfx in cand_prefixes:
                if dir_part.startswith(pfx):
                    parts = (dir_part + "Android.bp").split("/")
                    if pfx in ("cts/tests/", "cts/hostsidetests/", "cts/apps/", "cts/suite/", "device/google/", "test/vts-testcase/"):
                        if len(parts) >= 4:
                            refs.add("__GRP__:" + "/".join(parts[:3]) + "/")
                    else:
                        refs.add("__GRP__:" + pfx)
    if gk:
        grp_bps.setdefault(gk, []).append(rel_p)
        grp_defs.setdefault(gk, set()).update(m.group(1) for m in name_re.finditer(txt))
        grp_defs[gk].add("__GRP__:" + gk)
        grp_out.setdefault(gk, set()).update(refs)
    else:
        non_cand_refs |= refs

kept = set(grp_bps)
while True:
    ref_sources = {s: {"__ROOT__"} for s in non_cand_refs}
    for g in kept:
        for s in grp_out[g]:
            ref_sources.setdefault(s, set()).add(g)
    removed = {g for g in kept if all(len(ref_sources.get(m, set()) - {g}) == 0 for m in grp_defs[g])}
    if not removed:
        break
    kept -= removed

dropped = sorted(set(grp_bps) - kept)
dropped_bps = sum(len(grp_bps[g]) for g in dropped)
if dropped:
    with open(product_mk, "a") as fp:
        fp.write("\n# Auto-pruned zero-ref test/OEM subtrees to minimize Soong memory\n")
        for g in dropped:
            fp.write(f"PRODUCT_SOURCE_ROOT_DIRS += -{g}\n")
print(f"[+] Excluded {len(dropped)} zero-ref dir groups ({dropped_bps} Android.bp files) via PRODUCT_SOURCE_ROOT_DIRS.")
PYEOF
}

sync_tree() {
    export PATH="${HOME}/bin:${PATH}"
    mkdir -p "${WORKDIR}" "${ARTIFACTS_DIR}"
    cd "${WORKDIR}"

    git config --global user.name "CircleCI Builder"
    git config --global user.email "circleci-builder@users.noreply.github.com"
    git config --global color.ui false

    echo "[*] Initializing crDroid 17.0 shallow manifest..."
    local use_pinned_manifest=false
    local pinned_src=""
    if [ "${BUILD_STAGE}" != "fresh" ]; then
        if [ -s "${META_DIR}/pinned_manifest.xml" ]; then
            pinned_src="${META_DIR}/pinned_manifest.xml"
        else
            local expected_key meta_content="" remote_key=""
            expected_key="$(compute_cache_key)"
            if setup_rclone >/dev/null 2>&1; then
                meta_content="$(rclone cat --retries=3 "${RCLONE_REMOTE}${GDRIVE_FOLDER}/${OUT_META_NAME}" 2>/dev/null || true)"
            fi
            if [ -z "${meta_content}" ]; then
                meta_content="$(fetch_gh_release_meta 2>/dev/null || true)"
            fi
            remote_key="$(awk -F= '/^cache_key=/{print $2; exit}' <<<"${meta_content}")"
            if [ -n "${remote_key}" ] && [ "${remote_key}" = "${expected_key}" ]; then
                mkdir -p "${ARTIFACTS_DIR}"
                if [ -n "${RCLONE_REMOTE}" ] && rclone copyto --retries=3 "${RCLONE_REMOTE}${GDRIVE_FOLDER}/manifest-pinned.xml" "${ARTIFACTS_DIR}/manifest-pinned.xml.restored" 2>/dev/null && [ -s "${ARTIFACTS_DIR}/manifest-pinned.xml.restored" ]; then
                    pinned_src="${ARTIFACTS_DIR}/manifest-pinned.xml.restored"
                elif download_gh_release_asset "manifest-pinned.xml" "${ARTIFACTS_DIR}/manifest-pinned.xml.restored" 2>/dev/null && [ -s "${ARTIFACTS_DIR}/manifest-pinned.xml.restored" ]; then
                    pinned_src="${ARTIFACTS_DIR}/manifest-pinned.xml.restored"
                fi
            fi
        fi
        if [ -n "${pinned_src}" ] && [ -s "${pinned_src}" ]; then
            use_pinned_manifest=true
        fi
    fi
    repo init -u https://github.com/crdroidandroid/android.git -b 17.0 --depth=1 --git-lfs --no-clone-bundle
    if [ "${use_pinned_manifest}" = "true" ]; then
        echo "[*] Using pinned manifest (${pinned_src}) to keep cross-run out/ checkpoint consistent..."
        cp -f "${pinned_src}" "${WORKDIR}/.repo/manifests/pinned.xml"
        repo init -m pinned.xml
        cp -f "${pinned_src}" "${ARTIFACTS_DIR}/manifest-pinned.xml"
    fi

    if [ "${use_pinned_manifest}" != "true" ] || ! grep -q 'device/samsung/j3y17lte' "${pinned_src}"; then
        mkdir -p "${WORKDIR}/.repo/local_manifests"
        cp -f "${META_DIR}/local_manifests/j3y17lte_crdroid17.xml" \
            "${WORKDIR}/.repo/local_manifests/j3y17lte_crdroid17.xml"
    fi

    # Sync build metadata first so active clang/rust toolchains are detected accurately.
    local ALL_PROJECTS
    ALL_PROJECTS="$(repo list -a -p)"
    local meta_repos=()
    for p in build/soong build/release vendor/lineage; do
        if grep -qx "${p}" <<<"${ALL_PROJECTS}"; then
            meta_repos+=("${p}")
        fi
    done
    if [ "${#meta_repos[@]}" -lt 2 ]; then
        echo "[-] Expected build/soong and vendor/lineage in repo list, got: ${meta_repos[*]}" >&2
        return 1
    fi
    sync_batch "build-metadata" "${meta_repos[@]}"
    detect_active_toolchains

    mapfile -t PREBUILT_HEAVY < <(grep -E '^prebuilts/(clang|rust|rust-toolchain)(/|$)' <<<"${ALL_PROJECTS}" || true)
    mapfile -t PREBUILT_OTHER < <(grep '^prebuilts/' <<<"${ALL_PROJECTS}" | grep -vE '^prebuilts/(clang|rust|rust-toolchain)(/|$)' || true)
    mapfile -t SRC_CTS_EXT_DEV < <(grep -E '^(cts|external|device)(/|$)' <<<"${ALL_PROJECTS}" || true)
    mapfile -t SRC_FW_SYS_ART < <(grep -E '^(frameworks|system|art|bionic|bootable|build|dalvik|libcore|libnativehelper)(/|$)' <<<"${ALL_PROJECTS}" | grep -vE '^(build/soong|build/release)$' || true)
    mapfile -t SRC_REST < <(grep -vE '^(prebuilts|cts|external|device|frameworks|system|art|bionic|bootable|build|dalvik|libcore|libnativehelper|vendor/lineage)(/|$)' <<<"${ALL_PROJECTS}" || true)

    sync_batch "prebuilts-compilers" "${PREBUILT_HEAVY[@]}"
    prune_prebuilts_bloat
    show_disk "after-compilers-prune"

    sync_batch "prebuilts-rest" "${PREBUILT_OTHER[@]}"
    prune_prebuilts_bloat
    show_disk "after-prebuilts-prune"

    # Sync 1,188 source repos in 3 batches and purge non-patched .repo/project-objects after each batch
    # so disk usage stays ~30 GiB lower during sync.
    sync_batch "src-cts-external-device" "${SRC_CTS_EXT_DEV[@]}"
    prune_git_for_unpatched_repos
    prune_heavy_media_payloads
    show_disk "after-src-batch1-prune"

    sync_batch "src-fw-system-art" "${SRC_FW_SYS_ART[@]}"
    prune_git_for_unpatched_repos
    show_disk "after-src-batch2-prune"

    sync_batch "src-packages-hw-rest" "${SRC_REST[@]}"
    prune_git_for_unpatched_repos
    show_disk "after-full-sync-before-patches"

    echo "[*] Applying Android 17 / Linux 3.18 compatibility patches (with Blueprint 10GB RAM limit)..."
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

    echo "[*] Extracting SM-J330F configs + 64-bit Mesa/Panfrost vendor tree..."
    (
        cd "${WORKDIR}/device/samsung/j3y17lte"
        PYTHONPATH="${WORKDIR}/tools/extract-utils${PYTHONPATH:+:${PYTHONPATH}}" ./extract-j3y17lte-all.sh
    )

    echo "[*] Saving pinned repo manifest snapshot..."
    if [ ! -s "${ARTIFACTS_DIR}/manifest-pinned.xml" ]; then
        repo manifest -r -o "${ARTIFACTS_DIR}/manifest-pinned.xml" 2>/dev/null || true
    fi
    if [ ! -s "${ARTIFACTS_DIR}/manifest-pinned.xml" ] && [ -s "${ARTIFACTS_DIR}/repo-revs.json" ]; then
        local base_manifest="${ARTIFACTS_DIR}/manifest-base.xml"
        repo manifest -o "${base_manifest}" 2>/dev/null || true
        if [ -s "${base_manifest}" ]; then
            python3 - "${WORKDIR}" "${base_manifest}" "${ARTIFACTS_DIR}/repo-revs.json" "${ARTIFACTS_DIR}/manifest-pinned.xml" << 'PY'
import json, subprocess, sys, xml.etree.ElementTree as ET
from pathlib import Path
workdir, base_path, revs_path, out_path = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4])
revs = json.loads(revs_path.read_text())
tree = ET.parse(base_path)
root = tree.getroot()
pinned = 0
for proj in root.findall("project"):
    rel = proj.attrib.get("path") or proj.attrib.get("name", "")
    rev = revs.get(rel)
    if not rev and (workdir / rel / ".git").exists():
        try:
            rev = subprocess.check_output(
                ["git", "-C", str(workdir / rel), "rev-parse", "HEAD"],
                stderr=subprocess.DEVNULL, text=True
            ).strip()
        except Exception:
            rev = ""
    if rev:
        proj.set("revision", rev)
        pinned += 1
tree.write(out_path, encoding="utf-8", xml_declaration=True)
print(f"[*] Synthesized pinned manifest ({pinned} projects pinned from repo-revs.json + kept repos).")
PY
        fi
    fi

    echo "[*] Pruning remaining .repo, .git metadata, extract temp, and non-build media payloads..."
    rm -rf "${WORKDIR}/vendor/samsung/tmp"
    rm -rf "${WORKDIR}/.repo"
    find "${WORKDIR}" -maxdepth 6 -name ".git" -exec rm -rf {} + 2>/dev/null || true

    detect_active_toolchains
    prune_unused_toolchains
    prune_heavy_media_payloads
    generate_source_root_excludes
    normalize_src_mtimes

    show_disk "after-prune"
    du -d 2 -h "${WORKDIR}" 2>/dev/null | sort -hr | head -n 25 || true
    [ -d "${WORKDIR}/prebuilts/rust-toolchain" ] && du -d 2 -h "${WORKDIR}/prebuilts/rust-toolchain" 2>/dev/null | sort -hr | head -n 12 || true
    du -d 2 -h /usr /opt /var 2>/dev/null | sort -hr | head -n 12 || true
}

GDRIVE_FOLDER="${GDRIVE_FOLDER:-crdroid17-j3y17lte}"
CCACHE_ARCHIVE_NAME="${CCACHE_ARCHIVE_NAME:-ccache-arm64.tar.zst}"
CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-8G}"
OUT_ARCHIVE_NAME="${OUT_ARCHIVE_NAME:-out-checkpoint.tar.zst}"
OUT_META_NAME="${OUT_META_NAME:-out-checkpoint.meta}"
OUT_RELEASE_TAG="${OUT_RELEASE_TAG:-out-checkpoint}"
CACHE_EPOCH="${CACHE_EPOCH:-v3}"
BUILD_STAGE="${BUILD_STAGE:-auto}"
MAX_BUILD_MINUTES="${MAX_BUILD_MINUTES:-250}"
RCLONE_REMOTE=""

normalize_src_mtimes() {
    echo "[*] Normalizing source tree mtimes to 2026-01-01T00:00:00Z for cross-run out/ resume..."
    find "${WORKDIR}" -path "${WORKDIR}/out" -prune -o -print0 2>/dev/null \
        | xargs -0 -r -P4 -n 2000 touch -h -d '@1767225600' 2>/dev/null || true
}

compute_cache_key() {
    {
        echo "epoch=${CACHE_EPOCH}"
        echo "variant=${BUILD_VARIANT}"
        echo "clean_debug=${CLEAN_DEBUG_SYMBOLS}"
        echo "workdir=${WORKDIR}"
        sha256sum "${META_DIR}/local_manifests/j3y17lte_crdroid17.xml"
        find "${META_DIR}/patches" -type f | sort | xargs sha256sum
    } | sha256sum | awk '{print $1}'
}

export_deterministic_build_env() {
    export BUILD_USERNAME="builder"
    export BUILD_HOSTNAME="crdroid-ci"
    export BUILD_NUMBER="eng.ci.20261219"
    export BUILD_DATETIME="1766102400"
    export TZ="UTC"
    export LC_ALL="C"
}

fetch_gh_release_meta() {
    local repo="${GITHUB_REPOSITORY:-}"
    local token="${GH_RELEASE_TOKEN:-${GITHUB_TOKEN:-}}"
    [ -n "${repo}" ] && [ -n "${token}" ] || return 1
    python3 - "${repo}" "${token}" "${OUT_RELEASE_TAG}" "${OUT_META_NAME}" <<'PY'
import json, sys, urllib.request
repo, token, tag, asset_name = sys.argv[1:5]
hdrs = {"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json", "User-Agent": "crdroid-ci"}
try:
    req = urllib.request.Request(f"https://api.github.com/repos/{repo}/releases/tags/{tag}", headers=hdrs)
    rel = json.loads(urllib.request.urlopen(req, timeout=25).read())
    for a in rel.get("assets", []):
        if a.get("name") == asset_name:
            areq = urllib.request.Request(a["url"], headers={"Authorization": f"Bearer {token}", "Accept": "application/octet-stream", "User-Agent": "crdroid-ci"})
            sys.stdout.buffer.write(urllib.request.urlopen(areq, timeout=25).read())
            sys.exit(0)
except Exception:
    pass
sys.exit(1)
PY
}

download_gh_release_asset() {
    local asset_name="$1"
    local dest="$2"
    local repo="${GITHUB_REPOSITORY:-}"
    local token="${GH_RELEASE_TOKEN:-${GITHUB_TOKEN:-}}"
    [ -n "${repo}" ] && [ -n "${token}" ] || return 1
    local asset_url
    asset_url="$(python3 - "${repo}" "${token}" "${OUT_RELEASE_TAG}" "${asset_name}" <<'PY'
import json, sys, urllib.request
repo, token, tag, name = sys.argv[1:5]
hdrs = {"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json", "User-Agent": "crdroid-ci"}
try:
    req = urllib.request.Request(f"https://api.github.com/repos/{repo}/releases/tags/{tag}", headers=hdrs)
    rel = json.loads(urllib.request.urlopen(req, timeout=25).read())
    for a in rel.get("assets", []):
        if a.get("name") == name:
            print(a["url"])
            sys.exit(0)
except Exception:
    pass
sys.exit(1)
PY
)" || return 1
    curl -fsSL --retry 5 --retry-delay 10 --retry-all-errors \
        -H "Authorization: Bearer ${token}" \
        -H "Accept: application/octet-stream" \
        -o "${dest}" "${asset_url}"
}

restore_out_checkpoint() {
    [ "${BUILD_STAGE}" != "fresh" ] || {
        echo "[*] BUILD_STAGE=fresh requested; skipping out/ checkpoint restore."
        return 1
    }
    local expected_key meta_content="" meta_src="" remote_dir=""
    expected_key="$(compute_cache_key)"

    if setup_rclone >/dev/null 2>&1; then
        remote_dir="${RCLONE_REMOTE}${GDRIVE_FOLDER}"
        meta_content="$(rclone cat --retries=3 "${remote_dir}/${OUT_META_NAME}" 2>/dev/null || true)"
        [ -n "${meta_content}" ] && meta_src="gdrive"
    fi
    if [ -z "${meta_content}" ]; then
        meta_content="$(fetch_gh_release_meta 2>/dev/null || true)"
        [ -n "${meta_content}" ] && meta_src="ghrelease"
    fi
    if [ -z "${meta_content}" ]; then
        echo "[*] No out/ checkpoint metadata found on Google Drive or GitHub Release (${OUT_RELEASE_TAG})."
        return 1
    fi

    local remote_key remote_workdir remote_stage remote_parts remote_storage
    remote_key="$(awk -F= '/^cache_key=/{print $2; exit}' <<<"${meta_content}")"
    remote_workdir="$(awk -F= '/^workdir=/{print $2; exit}' <<<"${meta_content}")"
    remote_stage="$(awk -F= '/^progress=/{print $2; exit}' <<<"${meta_content}")"
    remote_parts="$(awk -F= '/^parts=/{print $2; exit}' <<<"${meta_content}")"
    remote_storage="$(awk -F= '/^storage=/{print $2; exit}' <<<"${meta_content}")"
    [ -n "${remote_storage}" ] || remote_storage="${meta_src}"
    echo "[*] Found out/ checkpoint (${remote_storage}): key=${remote_key:0:12} workdir=${remote_workdir} progress=[${remote_stage}] parts=[${remote_parts:-single}]"
    if [ "${remote_key}" != "${expected_key}" ] || [ "${remote_workdir}" != "${WORKDIR}" ]; then
        echo "[!] Checkpoint key/workdir mismatch (expected key=${expected_key:0:12} workdir=${WORKDIR}); starting fresh."
        return 1
    fi

    local ckpt_dir="$(dirname "${WORKDIR}")/.out_ckpt_restore"
    rm -rf "${ckpt_dir}" "${WORKDIR}/out"
    mkdir -p "${ckpt_dir}"

    local ok=true
    if [ -n "${remote_parts}" ]; then
        IFS=',' read -r -a part_arr <<<"${remote_parts}"
        for p in "${part_arr[@]}"; do
            [ -n "${p}" ] || continue
            echo "[*] Downloading checkpoint chunk ${p} (${remote_storage})..."
            local got=false
            if [ "${remote_storage}" = "gdrive" ] && [ -n "${remote_dir}" ]; then
                for delay in 0 20 60; do
                    [ "${delay}" -eq 0 ] || sleep "${delay}"
                    if rclone copyto --retries=3 --low-level-retries=8 --tpslimit=2 "${remote_dir}/${p}" "${ckpt_dir}/${p}"; then
                        got=true
                        break
                    fi
                done
            fi
            if [ "${got}" = "false" ]; then
                if download_gh_release_asset "${p}" "${ckpt_dir}/${p}"; then
                    got=true
                fi
            fi
            if [ "${got}" = "false" ] || [ ! -s "${ckpt_dir}/${p}" ]; then
                echo "[!] Failed downloading chunk ${p}."
                ok=false
                break
            fi
        done
        if [ "${ok}" = "true" ]; then
            echo "[*] Extracting ${#part_arr[@]} checkpoint chunk(s) into ${WORKDIR}..."
            set +e
            cat "${ckpt_dir}"/out-ckpt.tar.zst.part* | tar -I "zstd -d -T0" -xf - -C "${WORKDIR}"
            local ext_rc=$?
            set -e
            [ "${ext_rc}" -eq 0 ] || ok=false
        fi
    elif [ -n "${remote_dir}" ]; then
        echo "[*] Streaming legacy single-file ${OUT_ARCHIVE_NAME} from Google Drive into ${WORKDIR}..."
        set +e
        rclone cat --retries=3 "${remote_dir}/${OUT_ARCHIVE_NAME}" | tar -I "zstd -d -T0" -xf - -C "${WORKDIR}"
        local ext_rc=$?
        set -e
        [ "${ext_rc}" -eq 0 ] || ok=false
    else
        ok=false
    fi
    rm -rf "${ckpt_dir}"

    if [ "${ok}" = "true" ]; then
        rm -f "${WORKDIR}/out/.lock" "${WORKDIR}/out/.ninja_lock" "${WORKDIR}/out/soong/.lock"
        mkdir -p "${WORKDIR}/out/soong/.temp"
        if [ -s "${WORKDIR}/out/soong/build.lineage_j3y17lte.ninja" ] && [ -s "${WORKDIR}/out/combined-lineage_j3y17lte.ninja" ]; then
            echo "[+] Restored out/ checkpoint ($(du -sh "${WORKDIR}/out" 2>/dev/null | awk '{print $1}'), ninja_log lines=$(wc -l < "${WORKDIR}/out/.ninja_log" 2>/dev/null || echo 0))."
            return 0
        fi
        echo "[!] Restored out/ archive is missing ninja files; discarding."
    else
        echo "[!] Failed restoring out/ checkpoint; starting fresh."
    fi
    rm -rf "${WORKDIR}/out"
    return 1
}

save_out_checkpoint() {
    [ -d "${WORKDIR}/out" ] || return 1
    [ -s "${WORKDIR}/out/soong/build.lineage_j3y17lte.ninja" ] || {
        echo "[!] No Soong ninja graph in out/; skipping out/ checkpoint upload."
        return 1
    }
    local cache_key out_gb progress_line ckpt_dir avail_gb
    cache_key="$(compute_cache_key)"
    out_gb="$(du -sh "${WORKDIR}/out" 2>/dev/null | awk '{print $1}' || echo unknown)"
    progress_line="$(grep -oE '\[[[:space:]]*[0-9]+%[[:space:]]+[0-9]+/[0-9]+\]' "${ARTIFACTS_DIR}/build.log" 2>/dev/null | tail -n 1 || echo "phase1")"
    ckpt_dir="$(dirname "${WORKDIR}")/.out_ckpt_save"
    rm -rf "${ckpt_dir}"
    mkdir -p "${ckpt_dir}"
    avail_gb="$(df -BG --output=avail "$(dirname "${WORKDIR}")" | awk 'NR==2{gsub(/[^0-9]/,"",$1); print $1+0}')"
    echo "[*] Packing out/ checkpoint (${out_gb}, ${progress_line}, avail=${avail_gb}G) into 1900 MiB zstd chunks..."
    if [ "${avail_gb}" -lt 10 ]; then
        echo "[!] Low disk (${avail_gb}G) for chunked checkpoint; skipping."
        rm -rf "${ckpt_dir}"
        return 1
    fi

    if ! tar -I "zstd -T0 -1" -cf - \
        --exclude='out/.lock' \
        --exclude='out/.ninja_lock' \
        --exclude='out/soong/.lock' \
        --exclude='out/soong/.temp/*' \
        -C "${WORKDIR}" out \
        | split -b 1900m -d -a 2 - "${ckpt_dir}/out-ckpt.tar.zst.part"; then
        echo "[-] Failed packing out/ checkpoint chunks."
        rm -rf "${ckpt_dir}"
        return 1
    fi

    local parts=() part_names=()
    shopt -s nullglob
    parts=("${ckpt_dir}"/out-ckpt.tar.zst.part*)
    shopt -u nullglob
    if [ "${#parts[@]}" -eq 0 ]; then
        echo "[-] No checkpoint chunks produced."
        rm -rf "${ckpt_dir}"
        return 1
    fi
    for f in "${parts[@]}"; do
        part_names+=("$(basename "${f}")")
    done
    local parts_csv
    parts_csv="$(IFS=,; echo "${part_names[*]}")"
    echo "[+] Packed ${#parts[@]} chunk(s): $(du -sh "${ckpt_dir}" | awk '{print $1}') total (${parts_csv})."

    local storage=""
    if setup_rclone >/dev/null 2>&1; then
        local remote_dir="${RCLONE_REMOTE}${GDRIVE_FOLDER}"
        echo "[*] Uploading ${#parts[@]} checkpoint chunk(s) to Google Drive (${remote_dir})..."
        rclone mkdir "${remote_dir}" >/dev/null 2>&1 || true
        local gdrive_ok=true
        for f in "${parts[@]}"; do
            local base uploaded=false
            base="$(basename "${f}")"
            for delay in 0 25 75 150; do
                if [ "${delay}" -gt 0 ]; then
                    echo "[*] Retrying Google Drive upload for ${base} after ${delay}s backoff..."
                    sleep "${delay}"
                fi
                if rclone copyto --retries=3 --low-level-retries=8 --drive-chunk-size=64M --tpslimit=2 "${f}" "${remote_dir}/${base}.tmp" \
                    && rclone moveto "${remote_dir}/${base}.tmp" "${remote_dir}/${base}"; then
                    uploaded=true
                    echo "[+] Uploaded ${base} to Google Drive."
                    break
                fi
                rclone deletefile "${remote_dir}/${base}.tmp" >/dev/null 2>&1 || true
            done
            if [ "${uploaded}" = "false" ]; then
                echo "[!] Google Drive upload failed for ${base} (likely HTTP 429); falling back to GitHub Release ${OUT_RELEASE_TAG}."
                gdrive_ok=false
                break
            fi
        done
        [ "${gdrive_ok}" = "true" ] && storage="gdrive"
    fi

    if [ -z "${storage}" ] && [ -n "${GITHUB_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
        storage="ghrelease"
        echo "[*] Writing ${OUT_META_NAME} and uploading ${#parts[@]} chunk(s) to GitHub Release ${OUT_RELEASE_TAG}..."
    fi
    if [ -z "${storage}" ]; then
        echo "[-] Neither Google Drive nor GitHub Release accepted out/ checkpoint."
        rm -rf "${ckpt_dir}"
        return 1
    fi

    cat > "${ckpt_dir}/${OUT_META_NAME}" <<EOF
cache_key=${cache_key}
workdir=${WORKDIR}
progress=${progress_line}
out_size=${out_gb}
parts=${parts_csv}
storage=${storage}
saved_at=$(date -u -Is)
run_number=${GITHUB_RUN_NUMBER:-manual}
sha=${GITHUB_SHA:-head}
EOF

    if [ "${storage}" = "gdrive" ]; then
        local remote_dir="${RCLONE_REMOTE}${GDRIVE_FOLDER}"
        if [ -s "${ARTIFACTS_DIR}/manifest-pinned.xml" ]; then
            rclone copyto --retries=3 "${ARTIFACTS_DIR}/manifest-pinned.xml" "${remote_dir}/manifest-pinned.xml" >/dev/null 2>&1 || true
        fi
        if rclone copyto --retries=3 "${ckpt_dir}/${OUT_META_NAME}" "${remote_dir}/${OUT_META_NAME}"; then
            echo "[+] Saved out/ checkpoint (${progress_line}, ${#parts[@]} chunk(s)) to Google Drive."
            rm -rf "${ckpt_dir}"
            return 0
        fi
        echo "[!] Failed uploading meta to Google Drive; mirroring meta+chunks to GitHub Release."
        storage="ghrelease"
        sed -i 's/^storage=.*/storage=ghrelease/' "${ckpt_dir}/${OUT_META_NAME}"
    fi

    if [ "${storage}" = "ghrelease" ]; then
        local all_files=("${parts[@]}" "${ckpt_dir}/${OUT_META_NAME}")
        [ -s "${ARTIFACTS_DIR}/manifest-pinned.xml" ] && all_files+=("${ARTIFACTS_DIR}/manifest-pinned.xml")
        if STRICT_UPLOAD="true" \
           RELEASE_TAG="${OUT_RELEASE_TAG}" \
           RELEASE_NAME="crDroid 17 Checkpoint (Run #${GITHUB_RUN_NUMBER:-manual})" \
           REPLACE_RELEASE="true" \
           upload_github_release "${all_files[@]}"; then
            echo "[+] Saved out/ checkpoint (${progress_line}, ${#parts[@]} chunk(s)) to GitHub Release ${OUT_RELEASE_TAG}."
            rm -rf "${ckpt_dir}"
            return 0
        fi
    fi

    echo "[-] Failed saving out/ checkpoint."
    rm -rf "${ckpt_dir}"
    return 1
}

setup_rclone() {
    [ -n "${RCLONE_CONF:-}" ] || return 1
    command -v rclone >/dev/null 2>&1 || return 1

    local conf_dir="${HOME}/.config/rclone"
    local conf_file="${conf_dir}/rclone.conf"
    mkdir -p "${conf_dir}"
    printf '%s\n' "${RCLONE_CONF}" | tr -d '\r' > "${conf_file}"
    if ! grep -qE '^[[:space:]]*\[[^]]+\]' "${conf_file}"; then
        tr -d ' \t\r\n' < "${conf_file}" | base64 -d | tr -d '\r' > "${conf_file}.dec" 2>/dev/null || true
        if grep -qE '^[[:space:]]*\[[^]]+\]' "${conf_file}.dec"; then
            mv -f "${conf_file}.dec" "${conf_file}"
        else
            rm -f "${conf_file}.dec" "${conf_file}"
            echo "[!] RCLONE_CONF is neither INI nor base64-INI; skipping Google Drive sync."
            return 1
        fi
    fi
    chmod 600 "${conf_file}"
    export RCLONE_CONFIG="${conf_file}"

    RCLONE_REMOTE="$(rclone listremotes 2>/dev/null | head -n1 || true)"
    if [ -z "${RCLONE_REMOTE}" ]; then
        echo "[!] No remote found in RCLONE_CONF; skipping Google Drive sync."
        return 1
    fi
    echo "[*] Google Drive remote configured (${RCLONE_REMOTE}${GDRIVE_FOLDER}/)."
    return 0
}

setup_ccache() {
    CCACHE_DIR="${CCACHE_DIR:-${RUNNER_TEMP:-${HOME}}/.ccache}"
    mkdir -p "${CCACHE_DIR}"

    export USE_CCACHE=1
    export CCACHE_EXEC="$(command -v ccache)"
    export CCACHE_DIR
    export CCACHE_COMPILERCHECK=content
    export CCACHE_SLOPPINESS="time_macros,include_file_mtime,include_file_ctime,file_macro"
    export CCACHE_BASEDIR="/"
    export CCACHE_CPP2=true

    cat > "${CCACHE_DIR}/ccache.conf" << EOF
max_size = ${CCACHE_MAXSIZE}
compression = true
compression_level = 3
compiler_check = content
sloppiness = time_macros,include_file_mtime,include_file_ctime,file_macro
base_dir = /
hash_dir = false
EOF
    ccache --set-config=cache_dir="${CCACHE_DIR}" >/dev/null 2>&1 || true
    echo "[*] ccache enabled at $(ccache -k cache_dir 2>/dev/null || echo "${CCACHE_DIR}") (max_size=${CCACHE_MAXSIZE}, zstd)."
}

shrink_swapfile_for_ninja() {
    local swap_file="${SWAP_FILE:-/swapfile}"
    # Keep Ninja graph & compilers in physical RAM instead of swapping out to SSD while RAM is free.
    sudo sysctl -w vm.swappiness=10 vm.vfs_cache_pressure=50 >/dev/null 2>&1 || true

    # Flush stale Soong pages out of zram so Ninja starts with clean swap/RAM headroom.
    for zdev in /dev/zram*; do
        [ -b "${zdev}" ] || continue
        sudo swapoff "${zdev}" 2>/dev/null || true
        sudo mkswap "${zdev}" >/dev/null 2>&1 && sudo swapon -p 100 "${zdev}" 2>/dev/null || true
    done

    [ -f "${swap_file}" ] || return 0
    local cur_gb
    cur_gb="$(du -BG "${swap_file}" 2>/dev/null | awk '{gsub(/[^0-9]/,"",$1); print $1+0}' || echo 0)"
    if [ "${cur_gb}" -le 8 ]; then
        return 0
    fi
    echo "[*] Soong+Kati finished; shrinking SSD swapfile from ${cur_gb}G to 8G (+2G zram = 10G swap, swappiness=20)..."
    sudo swapoff "${swap_file}" 2>/dev/null || return 0
    sudo rm -f "${swap_file}"
    for method in fallocate dd; do
        if [ "${method}" = "fallocate" ]; then
            sudo fallocate -l 8G "${swap_file}" 2>/dev/null || continue
        else
            sudo dd if=/dev/zero of="${swap_file}" bs=1M count=8192 status=none 2>/dev/null || break
        fi
        if sudo chmod 600 "${swap_file}" && sudo mkswap "${swap_file}" >/dev/null 2>&1 && sudo swapon -p 10 "${swap_file}" 2>/dev/null; then
            break
        fi
        sudo rm -f "${swap_file}"
    done
    sudo sysctl -w vm.swappiness=20 vm.vfs_cache_pressure=50 >/dev/null 2>&1 || true
    swapon --show || true
    show_disk "after-swap-shrink"
}

restore_ccache() {
    local pre_mb
    pre_mb="$(du -sm "${CCACHE_DIR}" 2>/dev/null | awk '{print $1+0}' || echo 0)"
    if [ "${pre_mb}" -ge 512 ]; then
        setup_ccache
        echo "[+] Using pre-restored ccache (${pre_mb} MiB from GitHub Actions cache); skipping duplicate GDrive pull."
        return 0
    fi
    setup_rclone || return 0
    local remote_dir="${RCLONE_REMOTE}${GDRIVE_FOLDER}"
    local remote_path="${remote_dir}/${CCACHE_ARCHIVE_NAME}"
    local tmp_tar="$(dirname "${CCACHE_DIR}")/${CCACHE_ARCHIVE_NAME}"

    local lsf_out
    if ! lsf_out="$(rclone lsf "${remote_dir}/" --include "${CCACHE_ARCHIVE_NAME}" 2>&1)"; then
        echo "[!] Google Drive rclone lsf failed: ${lsf_out}"
        return 0
    fi
    if ! grep -qx "${CCACHE_ARCHIVE_NAME}" <<<"${lsf_out}"; then
        echo "[*] No warm ${CCACHE_ARCHIVE_NAME} on Google Drive yet (cold cache run)."
        return 0
    fi

    echo "[*] Downloading warm ${CCACHE_ARCHIVE_NAME} from Google Drive..."
    rm -f "${tmp_tar}"
    if rclone copyto --retries=3 --transfers=4 "${remote_path}" "${tmp_tar}" && [ -s "${tmp_tar}" ]; then
        if tar --zstd -xf "${tmp_tar}" -C "${CCACHE_DIR}"; then
            setup_ccache
            touch "${CCACHE_DIR}/.restored_marker"
            echo "[+] Restored warm ccache ($(du -sh "${CCACHE_DIR}" | awk '{print $1}'))."
        else
            echo "[!] Failed extracting ${CCACHE_ARCHIVE_NAME}; starting with empty ccache."
            rm -rf "${CCACHE_DIR:?}"/*
            setup_ccache
        fi
    else
        echo "[!] Download failed for ${CCACHE_ARCHIVE_NAME}; continuing with cold ccache."
    fi
    rm -f "${tmp_tar}"
}

save_ccache() {
    [ -n "${CCACHE_DIR:-}" ] && [ -d "${CCACHE_DIR}" ] || return 0
    setup_rclone || return 0

    local size_mb
    size_mb="$(du -sm "${CCACHE_DIR}" 2>/dev/null | awk '{print $1+0}')"
    if [ "${size_mb}" -lt 32 ]; then
        echo "[*] ccache size (${size_mb} MiB) too small to upload."
        return 0
    fi

    if [ -f "${CCACHE_DIR}/.restored_marker" ]; then
        local changed
        changed="$(find "${CCACHE_DIR}" -type f -newer "${CCACHE_DIR}/.restored_marker" ! -name 'ccache.conf' ! -name '.restored_marker' ! -name 'stats*' ! -name '*.lock' -print -quit 2>/dev/null || true)"
        if [ -z "${changed}" ]; then
            echo "[*] ccache unchanged since Google Drive restore; skipping re-upload."
            return 0
        fi
    fi

    local remote_dir="${RCLONE_REMOTE}${GDRIVE_FOLDER}"
    local tmp_remote="${remote_dir}/${CCACHE_ARCHIVE_NAME}.tmp"
    local final_remote="${remote_dir}/${CCACHE_ARCHIVE_NAME}"
    rm -f "${CCACHE_DIR}/.restored_marker"
    echo "[*] Streaming ccache (${size_mb} MiB) with zstd directly to Google Drive..."
    rclone mkdir "${remote_dir}" >/dev/null 2>&1 || true
    local saved_cc=false
    for delay in 0 20 60; do
        [ "${delay}" -eq 0 ] || sleep "${delay}"
        set +e
        tar -I "zstd -T0 -1" -cf - -C "${CCACHE_DIR}" . | rclone rcat --retries=3 --low-level-retries=8 --drive-chunk-size=64M --tpslimit=2 "${tmp_remote}"
        local rc=$?
        set -e
        if [ "${rc}" -eq 0 ] && rclone moveto "${tmp_remote}" "${final_remote}"; then
            echo "[+] Warm ccache saved to ${final_remote}"
            saved_cc=true
            break
        fi
        rclone deletefile "${tmp_remote}" >/dev/null 2>&1 || true
    done
    [ "${saved_cc}" = "true" ] || echo "[!] Failed streaming ${CCACHE_ARCHIVE_NAME} to Google Drive (GHA cache fallback remains active)."
}

upload_to_gdrive() {
    local files=("$@")
    [ "${#files[@]}" -gt 0 ] || return 0
    setup_rclone || return 0

    local build_num="${GITHUB_RUN_NUMBER:-${CIRCLE_BUILD_NUM:-manual}}"
    local dest_dir="${RCLONE_REMOTE}${GDRIVE_FOLDER}/builds/run-${build_num}"
    echo "[*] Uploading ${#files[@]} artifact(s) to Google Drive (${dest_dir})..."
    rclone mkdir "${dest_dir}" >/dev/null 2>&1 || true
    for f in "${files[@]}"; do
        [ -s "${f}" ] || continue
        local base
        base="$(basename "${f}")"
        rclone copyto --retries=3 --drive-chunk-size=64M "${f}" "${dest_dir}/${base}" \
            || echo "[!] Google Drive upload failed for ${base}"
    done
}

upload_github_release() {
    local files=("$@")
    local build_num="${GITHUB_RUN_NUMBER:-${CIRCLE_BUILD_NUM:-manual}}"
    local tag="${RELEASE_TAG:-crdroid17-ci-${build_num}}"
    local release_name="${RELEASE_NAME:-crDroid 17 SM-J330F CI #${build_num}}"
    local repo="${GITHUB_REPOSITORY:-${CIRCLE_PROJECT_USERNAME:-}/${CIRCLE_PROJECT_REPONAME:-}}"
    local sha="${GITHUB_SHA:-${CIRCLE_SHA1:-HEAD}}"
    local token="${GH_RELEASE_TOKEN:-${GITHUB_TOKEN:-}}"

    if [ -z "${token}" ] || [ -z "${repo}" ] || [ "${repo}" = "/" ] || [ "${#files[@]}" -eq 0 ]; then
        return 0
    fi

    echo "[*] Publishing ${#files[@]} file(s) to GitHub Release ${tag} in ${repo}..."
    local resp release_id upload_url
    resp="$(curl -sSL -H "Authorization: Bearer ${token}" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${repo}/releases/tags/${tag}" || true)"
    release_id="$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("id",""))' <<<"${resp}" 2>/dev/null || true)"

    if [ -n "${release_id}" ] && [ "${REPLACE_RELEASE:-false}" = "true" ]; then
        curl -sSL -X DELETE \
            -H "Authorization: Bearer ${token}" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${repo}/releases/${release_id}" >/dev/null || true
        curl -sSL -X DELETE \
            -H "Authorization: Bearer ${token}" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${repo}/git/refs/tags/${tag}" >/dev/null || true
        release_id=""
    fi

    if [ -z "${release_id}" ]; then
        resp="$(curl -fsSL -X POST \
            -H "Authorization: Bearer ${token}" \
            -H "Accept: application/vnd.github+json" \
            -d "{\"tag_name\":\"${tag}\",\"name\":\"${release_name}\",\"body\":\"Automated arm64-only CI run #${build_num} (${sha}).\",\"prerelease\":true}" \
            "https://api.github.com/repos/${repo}/releases" || true)"
    fi

    upload_url="$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("upload_url","").split("{")[0])' <<<"${resp}" 2>/dev/null || true)"
    if [ -z "${upload_url}" ]; then
        echo "[!] Could not resolve GitHub Release upload_url."
        [ "${STRICT_UPLOAD:-false}" = "true" ] && return 1
        return 0
    fi

    local upload_rc=0
    for f in "${files[@]}"; do
        [ -s "${f}" ] || continue
        local base size_bytes
        base="$(basename "${f}")"
        size_bytes="$(stat -c '%s' "${f}" 2>/dev/null || echo 0)"
        if [ "${size_bytes}" -ge 2097152000 ]; then
            echo "[*] Skipping GitHub Release upload for ${base} (${size_bytes} bytes >= 2 GiB GitHub limit; uploaded to Google Drive)."
            [ "${STRICT_UPLOAD:-false}" = "true" ] && upload_rc=1
            continue
        fi
        echo "[*] Uploading ${base} to GitHub Release ${tag}..."
        if ! curl -fsSL --retry 4 --retry-delay 10 --retry-all-errors -X POST \
            -H "Authorization: Bearer ${token}" \
            -H "Content-Type: application/octet-stream" \
            --data-binary "@${f}" \
            "${upload_url}?name=${base}" >/dev/null; then
            echo "[!] Upload failed for ${base}"
            upload_rc=1
        fi
    done
    [ "${STRICT_UPLOAD:-false}" = "true" ] && return "${upload_rc}"
    return 0
}

build_rom() {
    export PATH="${HOME}/bin:${PATH}"
    mkdir -p "${ARTIFACTS_DIR}"
    cd "${WORKDIR}"
    echo "running" > "${ARTIFACTS_DIR}/.build-state"

    export_deterministic_build_env
    setup_ccache
    echo "[*] Build env: variant=${BUILD_VARIANT} jobs=${BUILD_JOBS} clean_debug=${CLEAN_DEBUG_SYMBOLS} auto_chain=${AUTO_CHAIN:-unset} chain_depth=${CHAIN_DEPTH:-0} max_min=${MAX_BUILD_MINUTES} stage=${BUILD_STAGE}"
    export SKIP_ABI_CHECKS=true
    export SOONG_NINJA=ninja
    export SOONG_INCREMENTAL_ANALYSIS=false
    export NINJA_HIGHMEM_NUM_JOBS="${NINJA_HIGHMEM_NUM_JOBS:-2}"
    export GOGC=40
    export GOMEMLIMIT=12GiB
    if [ "${CLEAN_DEBUG_SYMBOLS}" = "true" ]; then
        export CLANG_DEFAULT_DEBUG_LEVEL=debug_level_0
    fi

    local build_start_epoch budget_secs
    build_start_epoch="$(date +%s)"
    budget_secs="$(( MAX_BUILD_MINUTES * 60 ))"

    # Keep GitHub Runner daemon responsive and protected from OOM / swap starvation.
    for rpid in $(pgrep -f 'Runner\.(Listener|Worker)' 2>/dev/null || true); do
        echo -900 | sudo tee "/proc/${rpid}/oom_score_adj" >/dev/null 2>&1 || true
        sudo renice -n -10 -p "${rpid}" >/dev/null 2>&1 || true
        sudo ionice -c 1 -n 0 -p "${rpid}" >/dev/null 2>&1 || true
    done
    sync
    echo 1 | sudo tee /proc/sys/vm/drop_caches >/dev/null 2>&1 || true

    # Lower CPU, disk & OOM priority of this build shell so all mka/Soong/Ninja children
    # never starve the GitHub Runner worker or swap I/O (mka is a bash function).
    echo 300 | sudo tee "/proc/$$/oom_score_adj" >/dev/null 2>&1 || true
    renice -n 10 -p "$$" >/dev/null 2>&1 || true
    ionice -c 2 -n 7 -p "$$" >/dev/null 2>&1 || true

    # 60s heartbeat records disk/RAM/swap headroom up to any failure or completion,
    # and pushes compact live telemetry to Google Drive every 3 minutes.
    local gdrive_live_ok=false
    if setup_rclone >/dev/null 2>&1; then
        gdrive_live_ok=true
    fi
    df -h "${WORKDIR}" > "${ARTIFACTS_DIR}/disk-history.log" 2>/dev/null || true
    (
        tick=0
        while true; do
            sleep 60
            tick=$((tick + 1))
            line="[heartbeat $(date -u +%H:%M:%SZ)] $(df -h "${WORKDIR}" | awk 'NR==2{printf "disk_used=%s avail=%s (%s)", $3, $4, $5}') $(free -m | awk '/Mem:/{printf "mem_used=%sM avail=%sM ", $3, $7} /Swap:/{printf "swap_used=%sM/%sM", $3, $2}')"
            echo "${line}"
            echo "${line}" >> "${ARTIFACTS_DIR}/disk-history.log" 2>/dev/null || true
            if [ "${gdrive_live_ok}" = "true" ] && [ $((tick % 3)) -eq 0 ]; then
                {
                    echo "Run #${GITHUB_RUN_NUMBER:-manual} (${GITHUB_SHA:-head}) @ $(date -u -Is)"
                    df -h / "${WORKDIR}" 2>/dev/null || true
                    free -m 2>/dev/null || true
                    ccache -s 2>/dev/null | head -n 12 || true
                    echo "=== last 8 heartbeats ==="
                    tail -n 8 "${ARTIFACTS_DIR}/disk-history.log" 2>/dev/null || true
                    echo "=== last 25 build.log lines ==="
                    tail -n 25 "${ARTIFACTS_DIR}/build.log" 2>/dev/null || true
                } > "${ARTIFACTS_DIR}/.live-status.tmp" 2>/dev/null || true
                rclone copyto "${ARTIFACTS_DIR}/.live-status.tmp" \
                    "${RCLONE_REMOTE}${GDRIVE_FOLDER}/live-status.txt" >/dev/null 2>&1 || true
            fi
        done
    ) &
    HB_PID=$!
    trap 'kill "${HB_PID}" 2>/dev/null || true' EXIT

    show_disk "before-build"
    : > "${ARTIFACTS_DIR}/build.log"

    local restored_out=false
    if restore_out_checkpoint 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log"; then
        restored_out=true
    fi

    set +u
    export USE_THINLTO_CACHE=false

    local mka_rc=0
    if [ "${restored_out}" = "false" ]; then
        source build/envsetup.sh
        if ! breakfast j3y17lte "${BUILD_VARIANT}" >"${ARTIFACTS_DIR}/breakfast.log" 2>&1; then
            cat "${ARTIFACTS_DIR}/breakfast.log"
            cp -f "${ARTIFACTS_DIR}/breakfast.log" "${ARTIFACTS_DIR}/build.log"
            echo "error" > "${ARTIFACTS_DIR}/.build-state"
            return 1
        fi
        cat "${ARTIFACTS_DIR}/breakfast.log" | tee -a "${ARTIFACTS_DIR}/build.log"
        # Allow kernel to page cold Soong data cleanly to /mnt/swapfile while preserving 256MiB headroom for GitHub Runner.Worker.
        sudo sysctl -w vm.swappiness=60 vm.page-cluster=0 vm.vfs_cache_pressure=150 vm.min_free_kbytes=262144 >/dev/null 2>&1 || true
        echo "[*] Phase 1: generating Soong/Kati ninja graph for crdroid_j3y17lte-${BUILD_VARIANT} (--skip-ninja, GOMEMLIMIT=${GOMEMLIMIT})..." | tee -a "${ARTIFACTS_DIR}/build.log"
        set +e
        mka --skip-ninja bacon 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log"
        local soong_rc="${PIPESTATUS[0]}"
        set -e
        if [ "${soong_rc}" -ne 0 ]; then
            set -u
            echo "error" > "${ARTIFACTS_DIR}/.build-state"
            return "${soong_rc}"
        fi
        ls -la "${WORKDIR}/out/"*.ninja "${WORKDIR}/out/soong/"*.ninja 2>/dev/null | tee -a "${ARTIFACTS_DIR}/build.log" || true
        cp -f "${WORKDIR}/out/soong/soong.environment.used."* "${ARTIFACTS_DIR}/" 2>/dev/null || true
    else
        echo "[+] Skipping Phase 1 (Soong+Kati); resuming directly from restored out/ ninja graph!" | tee -a "${ARTIFACTS_DIR}/build.log"
        ls -la "${WORKDIR}/out/"*.ninja "${WORKDIR}/out/soong/"*.ninja 2>/dev/null | tee -a "${ARTIFACTS_DIR}/build.log" || true
    fi

    shrink_swapfile_for_ninja 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log" || true
    restore_ccache 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log" || true
    ccache -z >/dev/null 2>&1 || true

    local elapsed_secs remaining_secs
    elapsed_secs="$(( $(date +%s) - build_start_epoch ))"
    remaining_secs="$(( budget_secs - elapsed_secs ))"
    if [ "${remaining_secs}" -lt 600 ]; then
        remaining_secs=600
    fi

    echo "[*] Phase 2: building crdroid_j3y17lte-${BUILD_VARIANT} (arm64-only) with -j${BUILD_JOBS}, highmem=${NINJA_HIGHMEM_NUM_JOBS}, budget=${remaining_secs}s, restored_out=${restored_out}..." | tee -a "${ARTIFACTS_DIR}/build.log"
    ccache -s 2>/dev/null | tee -a "${ARTIFACTS_DIR}/build.log" || true

    local combined_ninja="${WORKDIR}/out/combined-lineage_j3y17lte.ninja"
    set +e
    if [ "${restored_out}" = "true" ] && [ -s "${combined_ninja}" ] && [ -x "${WORKDIR}/prebuilts/build-tools/linux-x86/bin/ninja" ] && [ -d "${WORKDIR}/out/.path" ]; then
        echo "[*] Launching ninja directly on ${combined_ninja} (bypassing soong_ui regeneration & path_interposer)..." | tee -a "${ARTIFACTS_DIR}/build.log"
        local direct_path="${WORKDIR}/prebuilts/build-tools/path/linux-x86:${WORKDIR}/prebuilts/build-tools/linux-x86/bin:${WORKDIR}/prebuilts/jdk/jdk21/linux-x86/bin:${PATH}"
        timeout --signal=INT --kill-after=60 "${remaining_secs}" \
            env PATH="${direct_path}" \
            TMPDIR="${WORKDIR}/out/soong/.temp" \
            "${WORKDIR}/prebuilts/build-tools/linux-x86/bin/ninja" \
            -j"${BUILD_JOBS}" -d keepdepfile -d keeprsp -w dupbuild=err \
            -f "${combined_ninja}" bacon 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log"
        mka_rc="${PIPESTATUS[0]}"
    else
        timeout --signal=INT --kill-after=60 "${remaining_secs}" \
            bash -c 'source build/envsetup.sh >/dev/null && breakfast j3y17lte "$1" >/dev/null && exec build/soong/soong_ui.bash --make-mode -j"$2" bacon' \
            _ "${BUILD_VARIANT}" "${BUILD_JOBS}" 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log"
        mka_rc="${PIPESTATUS[0]}"
    fi
    set -e
    set -u
    echo "=== ccache stats (after build, rc=${mka_rc}) ===" | tee -a "${ARTIFACTS_DIR}/build.log"
    ccache -s 2>/dev/null | tee -a "${ARTIFACTS_DIR}/build.log" || true

    if [ "${mka_rc}" -eq 124 ]; then
        echo "[*] Clean stage pause reached (${MAX_BUILD_MINUTES}m budget); saving out/ checkpoint..." | tee -a "${ARTIFACTS_DIR}/build.log"
        if save_out_checkpoint 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log"; then
            echo "paused" > "${ARTIFACTS_DIR}/.build-state"
            return 0
        fi
        echo "error" > "${ARTIFACTS_DIR}/.build-state"
        return 1
    fi
    if [ "${mka_rc}" -ne 0 ]; then
        echo "[!] Build failed (rc=${mka_rc}); attempting to checkpoint out/ so fix-and-retry resumes fast..." | tee -a "${ARTIFACTS_DIR}/build.log"
        save_out_checkpoint 2>&1 | tee -a "${ARTIFACTS_DIR}/build.log" || true
        echo "error" > "${ARTIFACTS_DIR}/.build-state"
        return "${mka_rc}"
    fi

    echo "done" > "${ARTIFACTS_DIR}/.build-state"
    show_disk "after-build"

    local out_dir="${WORKDIR}/out/target/product/j3y17lte"
    local staged=()
    shopt -s nullglob
    local zips=("${out_dir}"/crDroidAndroid-*.zip)
    if [ "${#zips[@]}" -eq 0 ]; then
        zips=("${out_dir}"/lineage_*.zip)
    fi
    for z in "${zips[@]}"; do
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
        echo "[-] Build finished without producing ROM zip in ${out_dir}" >&2
        exit 1
    fi

    upload_to_gdrive "${staged[@]}"
    upload_github_release "${staged[@]}"
    echo "[+] Build & artifact staging completed cleanly!"
}

collect_logs() {
    export PATH="${HOME}/bin:${PATH}"
    mkdir -p "${ARTIFACTS_DIR}"
    {
        echo "Timestamp: $(date -u -Is)"
        echo "Build outcome: ${BUILD_OUTCOME:-unknown}"
        df -h "${WORKDIR}" / 2>/dev/null || df -h /
        free -h
        if [ -n "${CCACHE_DIR:-}" ] && command -v ccache >/dev/null 2>&1; then
            CCACHE_DIR="${CCACHE_DIR}" ccache -s 2>/dev/null || true
        fi
        ls -lh "${ARTIFACTS_DIR}" 2>/dev/null || true
    } > "${ARTIFACTS_DIR}/build-diagnostics.txt"

    if [ -f "${ARTIFACTS_DIR}/sync.log" ]; then
        tail -n 300 "${ARTIFACTS_DIR}/sync.log" > "${ARTIFACTS_DIR}/sync-tail.log" || true
    fi
    if [ -f "${ARTIFACTS_DIR}/build.log" ]; then
        tail -n 400 "${ARTIFACTS_DIR}/build.log" > "${ARTIFACTS_DIR}/build-tail.log" || true
    fi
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

    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        {
            echo "### Build Diagnostics (outcome=${BUILD_OUTCOME:-unknown})"
            echo '```'
            cat "${ARTIFACTS_DIR}/build-diagnostics.txt"
            echo '```'
            for lf in sync-tail.log error-tail.log build-tail.log; do
                if [ -s "${ARTIFACTS_DIR}/${lf}" ]; then
                    echo "#### ${lf} (last 80 lines)"
                    echo '```'
                    tail -n 80 "${ARTIFACTS_DIR}/${lf}"
                    echo '```'
                fi
            done
        } >> "${GITHUB_STEP_SUMMARY}" || true
    fi

    if [ "${BUILD_OUTCOME:-}" != "success" ]; then
        local log_files=()
        for lf in build-diagnostics.txt disk-history.log sync-tail.log breakfast.log build-tail.log error-tail.log siso-output-tail.log siso-info-tail.log siso_failed_commands.sh; do
            [ -s "${ARTIFACTS_DIR}/${lf}" ] && log_files+=("${ARTIFACTS_DIR}/${lf}")
        done
        if [ "${#log_files[@]}" -gt 0 ]; then
            RELEASE_TAG="ci-latest-logs" \
            RELEASE_NAME="crDroid 17 CI Latest Failure Logs" \
            REPLACE_RELEASE="true" \
            upload_github_release "${log_files[@]}" || true
        fi
    fi

    save_ccache || true
}

case "${1:-}" in
    prep) prep ;;
    sync)
        mkdir -p "${ARTIFACTS_DIR}"
        sync_tree 2>&1 | tee "${ARTIFACTS_DIR}/sync.log"
        ;;
    build) build_rom ;;
    collect) collect_logs ;;
    *)
        echo "Usage: $0 {prep|sync|build|collect}" >&2
        exit 2
        ;;
esac
