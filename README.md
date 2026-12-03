# crDroid 17 (Android 17) Port for Samsung Galaxy J3 (2017) SM-J330F (`j3y17lte`)

- **Architecture**: `arm64-v8a` primary + `armeabi-v7a` secondary (`zygote64_32`, `core_64_bit.mk`)
- **Kernel**: `3.18.140` ([Rightcod/android_kernel_samsung_j3y17lte](https://github.com/Rightcod/android_kernel_samsung_j3y17lte)) with BakaSU + SUSFS v2.4.0 + fixed CPU/GPU DVFS + Android 17 backports
- **64-bit Graphics**: Mesa Panfrost GLES 2.0 via `libdrm-kbase` (`r29p0`) + `gralloc.exynos7570` (`64-bit`) mapper + `mapper@2.0` (`frameworks_native.patch`), paired with stock 32-bit `allocator@2.0` + `composer@2.1`
- **Connectivity**: Samsung SCSC `mx140` Wi-Fi/BT (`wlbtd`, `libwifi-hal-slsi`, `libbt-vendor`) + Shannon 310 RIL
- **Storage / Partitions**: Preserves stock `SM-J330F` partition table (`/vendor` inside `/system/vendor`, no separate `VENDOR` partition)

## Free Local Build (`$0`, reuses existing `~/lineage-23.2` objects)

```bash
chmod +x patches/apply_patches.sh sync_and_build.sh
./sync_and_build.sh
```

Ensure `WORKDIR` (defaults to `/mnt/storage/crdroid-17.0`) has sufficient free disk space (`>= 120 GB` recommended for full crDroid 17 `out/` alongside shallow checkout; if building with strict disk budget, set `USE_CCACHE=0` and tune `BUILD_JOBS=4`).

## Free Cloud CI (`$0`, No Credit Card — CircleCI Free `large.gen2`)

Included: [.circleci/config.yml](.circleci/config.yml) + [.circleci/build_crdroid17.sh](.circleci/build_crdroid17.sh) configured for `ubuntu-2404:current` (`large.gen2`: 4 vCPU, 16 GiB RAM, 150 GB SSD, 5h limit — supported on CircleCI Free without a card).
- Reclaims preinstalled VM caches/Docker bloat before sync.
- Shallow syncs `crdroidandroid/android` `17.0`, applies Linux `3.18` patches, extracts SM-J330F + 64-bit Panfrost blobs, then deletes `.repo`, `.git`, and non-Linux prebuilt payloads.
- Compiles with `USE_CCACHE=0`, `WITHOUT_CHECK_API=true`, and `CLANG_DEFAULT_DEBUG_LEVEL=debug_level_0` to fit inside `150 GB` and `< 5h`.
- Uploads `crDroidAndroid-*.zip`, `.sha256sum`, `boot.img`, and `recovery.img` to CircleCI Artifacts (and optionally GitHub Releases if `GH_RELEASE_TOKEN` is set in CircleCI Project Settings -> Environment Variables).
- Include `[skip ci]` in commit messages for documentation-only edits to avoid triggering a full ROM build.

## Credits & Upstream Sources
- `ReQoRB` (`lineage-24.0` Exynos 7870 / `3.18.140` Android 17 framework/eBPF/Gralloc2 patches & common SELinux)
- `manoedinata` (`mesa-kbase-j4lte`, `proprietary_vendor_samsung_j4lte` `stock-arm64` MIT 64-bit Panfrost + `gralloc64` on `kbase r29p0`)
- `obedtech0` (`samsung_j3y17lte_dump` `J330FXWS4CUD4` stock Pie Treble dump)
- `asarr22` (`Phantom_kernel_exynos_7570`) & `BakaSU` + `SUSFS v2.4.0`
