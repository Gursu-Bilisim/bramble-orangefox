## Pre-release test notes

Tested by the maintainer before publishing. Update this file for every release.

| Item | Value |
|---|---|
| Device | Google Pixel 4a (5G), bramble |
| ROM | lineage-24.0-20261226-NIGHTLY-bramble (Android 17) |
| Security patch (system / vendor) | 2026-12-01 / 2023-11-05 |
| Kernel (from the ROM boot.img) | 4.19.325-cip137-st21-g1a30e65b3214, clang 22.0.2 |
| Lock screen | pattern, Titan M (Weaver) |
| Image SHA-256 | fc5e1324a4fb0fde862b1b0af6f2bda7dc908534b29cc57a018db501a636cace |

This image is for lineage-24.0-20261226. The kernel changed from `cip136` to `cip137`, so the
v2026.11.09 image must not be flashed on this build, and this image must not be flashed on
lineage-24.0-20261024.

Changes from v2026.11.09: kernel modules, kernel and `dtbo` from lineage-24.0-20261226, security
patch 2026-12-01, and the shared `system/vold` patch with the `fscrypt` session keyring (used for
FBE v1 on other devices, no effect on bramble). This is a clean product build. The incremental
v2026.11.09 build still had a `libtar.so` with the older vold code; its `recovery` binary was up to
date.

Tests:

| Test | Result | Notes |
|---|---|---|
| ROM update from OrangeFox v2026.11.09 to the inactive slot | OK | microG installed from the new slot's Lineage recovery before the first boot; it was listed and its account was kept |
| Flash this image to the new slot after the first Android boot | OK | `fastboot flash vendor_boot_<slot>` |
| Decrypt /data with the pattern | OK | |
| ADB and MTP | OK | |
| Android boot with this vendor_boot | OK | |
| Android boot with a root-patched boot.img of this build | OK | |
| `patch-check.ps1` against the ROM zip | OK | `RESULT: match`, no `DECRYPT` line |
| `recovery-inspect.ps1` 2026.11.09 | OK | all lines |
| Files taken from the ROM (`first_stage_ramdisk`, `lib/modules`) | OK | 251 files in the image, identical to the ROM's |

Not repeated with this image: the `checkin` label after decrypting (tested with v2026.11.09),
USB-OTG storage, backup and restore, zip install and slot switching from OrangeFox (tested with
v2026.10.21 and v2026.10.22 on LineageOS 24.0).

Not tested: Format Data, repeated wrong patterns (Titan M throttling).
