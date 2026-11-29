| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 7.7 ± 0.5 |  |  |
| `fix (warm)` | 366.7 ± 14.9 | +4647.7% | (47.5x slower) |
| `fix (no-gc)` | 364.4 ± 12.5 | +4618.4% | (47.2x slower) |
| `fix (cold)` | 611.6 ± 37.8 | +7819.3% | (79.2x slower) |
| `iets (inc)` | 20.1 ± 0.9 | +160.7% | (2.6x slower) |
| `iets (warm)` | 448.7 ± 9.3 | +5709.7% | (58.1x slower) |
| `iets (cold)` | 857.6 ± 27.3 | +11003.9% | (111.0x slower) |
| `nix` | 2849.2 ± 30.5 | +36793.0% | (368.9x slower) |
| `lix` | 2925.4 ± 29.8 | +37778.6% | (378.8x slower) |
| `detsys` | 2252.4 ± 13.4 | +29065.2% | (291.7x slower) |
