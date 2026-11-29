| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 9.5 ± 0.5 |  |  |
| `fix (warm)` | 1619.6 ± 16.8 | +17005.0% | (171.0x slower) |
| `fix (no-gc)` | 1300.9 ± 73.2 | +13639.0% | (137.4x slower) |
| `fix (cold)` | 1710.4 ± 38.1 | +17964.2% | (180.6x slower) |
| `nix` | 6547.4 ± 94.8 | +69050.0% | (691.5x slower) |
| `lix` | 6545.0 ± 103.5 | +69024.6% | (691.2x slower) |
| `detsys` | 4569.5 ± 9.1 | +48160.9% | (482.6x slower) |
