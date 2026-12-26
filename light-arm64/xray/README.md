# Lightweight Xray bundle for aarch64 (ARM64 Keenetic routers)

This directory is used by [`install-xray.sh`](../../../install-xray.sh) — the low-storage
installation path for Keenetic routers with **AArch64 (ARM64)** CPUs. The installer selects
this bundle automatically on `aarch64` (and the `light/` bundle on `mipsel`).

## Contents

- `../opt/sbin/xray` — Xray-core `v26.12.22` (`Xray-linux-arm64-v8a`), packed with UPX 5.3.1:
  - original binary: 34,144,380 bytes (~32.6 MB), SHA-256
    `8c93d7893cbd54510232fa30c3e0a53282b1b531bc949f077976f86ee473bd42`;
  - packed binary: 10,446,072 bytes (~10.0 MB), SHA-256
    `bd4e21670c5dfc33f81bec6edbdd0f8551f67a10ce64c228f192ab13031c9063`;
  - at runtime UPX decompresses Xray into RAM (~33 MB), so keep enough free RAM.
- `LICENSE` — license of Xray-core (Mozilla Public License 2.0), copied from the release zip.
- XKeen-compatible `S99xkeen` init script (Redirect mode, `architecture="arm64-v8a"`) and clean
  default configs are stored under `../opt/etc/`.

## Source

- Xray-core release: <https://github.com/XTLS/Xray-core/releases/tag/v26.12.22>
  (asset `Xray-linux-arm64-v8a.zip`).
- Packed locally with [UPX](https://upx.github.io/) 5.3.1: `upx -9 xray`.
- GeoIP/GeoSite databases and the duplicate `xray_softfloat` binary are not installed. The
  default configs do not reference `geoip:`/`geosite:` assets.

## Install

The same command works on both mipsel and aarch64; `install-xray.sh` detects the architecture
and downloads the matching bundle from the repository:

```sh
curl -fsSL https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install-xray.sh | sh
```

Then install the panel:

```sh
curl -fsSL https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install.sh | sh
```
