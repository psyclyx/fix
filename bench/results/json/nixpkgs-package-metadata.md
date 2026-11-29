| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 6.8 ± 0.2 |  |  |
| `fix (warm)` | 356.8 ± 8.4 | +5141.1% | (52.4x slower) |
| `fix (cold)` | 545.8 ± 18.3 | +7916.8% | (80.2x slower) |
| `iets (inc)` | 13.6 ± 0.7 | +99.9% | (2.0x slower) |
| `iets (warm)` | 141.1 ± 7.7 | +1972.9% | (20.7x slower) |
| `iets (cold)` | 308.5 ± 21.7 | +4431.0% | (45.3x slower) |
| `nix` | 1562.6 ± 43.1 | +22851.1% | (229.5x slower) |
| `lix` | 1910.0 ± 21.9 | +27953.1% | (280.5x slower) |
| `detsys` | 905.6 ± 12.2 | +13201.0% | (133.0x slower) |
