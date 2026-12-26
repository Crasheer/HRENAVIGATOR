# Lightweight Xray bundle for mipsel (Keenetic Giga / KN-1010)

This directory is used by [`install-xray.sh`](../../../install-xray.sh) — the low-storage
installation path for Keenetic routers with **only ~55 MB of internal UBIFS storage**
(Keenetic Giga KN-1010 and similar `mipsel` devices).

## Contents

- `../../opt/sbin/xray` — Xray-core `v26.12.22` (`Xray-linux-mips32le`), packed with UPX 5.3.1:
  - original binary: 35,848,347 bytes (~34.2 MB), SHA-256
    `a63b83101c98a122617b36baeaeed5b548e4cefb85b741df8f8f2ec8e32ada45`;
  - packed binary: 9,324,228 bytes (~8.9 MB), SHA-256
    `65a34b568e6e86544cab32becb1c9a9adf9635158008ad73ec4cb21c2c16dd75`;
  - at runtime UPX decompresses Xray into RAM (~34 MB), so keep at least ~40 MB of free RAM.
- `LICENSE` — license of Xray-core (Mozilla Public License 2.0), copied from the release zip.
- XKeen-compatible `S99xkeen` init script (Redirect mode) and clean default configs are
  stored under `../opt/etc/`.

## Source

- Xray-core release: <https://github.com/XTLS/Xray-core/releases/tag/v26.12.22>
  (asset `Xray-linux-mips32le.zip`).
- Packed locally with [UPX](https://upx.github.io/) 5.3.1: `upx -9 xray`.
- GeoIP/GeoSite databases and the duplicate `xray_softfloat` binary are not installed, saving
  another ~10 MB of flash. The default configs do not reference `geoip:`/`geosite:` assets.

## Why

The full Xray `mips32le` binary does not fit on Giga's 55 MB internal storage together with
Entware and other packages. The UPX-packed binary fits and keeps the original Xray protocol
support; XKeen updater scripts are not included, only the compatible service init and configs
needed by HRENAVIGATOR.
