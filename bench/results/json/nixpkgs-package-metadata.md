| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 6.9 ± 0.3 |  |  |
| `fix (warm)` | 378.3 ± 12.3 | +5362.5% | (54.6x slower) |
| `fix (no-gc)` | 363.4 ± 8.0 | +5147.1% | (52.5x slower) |
| `fix (cold)` | 579.4 ± 23.2 | +8266.1% | (83.7x slower) |
| `iets (inc)` | 13.3 ± 0.5 | +92.7% | (1.9x slower) |
| `iets (warm)` | 139.2 ± 3.8 | +1910.3% | (20.1x slower) |
| `iets (cold)` | 301.5 ± 6.5 | +4252.8% | (43.5x slower) |
| `nix` | 1579.4 ± 7.0 | +22704.3% | (228.0x slower) |
| `lix` | 1920.5 ± 25.2 | +27628.6% | (277.3x slower) |
| `detsys` | 914.0 ± 17.9 | +13096.4% | (132.0x slower) |
