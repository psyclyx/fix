| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 8.1 ± 0.4 |  |  |
| `fix (warm)` | 754.6 ± 58.0 | +9209.6% | (93.1x slower) |
| `fix (cold)` | 914.4 ± 46.6 | +11181.0% | (112.8x slower) |
| `iets (inc)` | 28.0 ± 0.8 | +245.4% | (3.5x slower) |
| `iets (warm)` | 366.5 ± 7.1 | +4421.2% | (45.2x slower) |
| `iets (cold)` | 762.7 ± 16.9 | +9310.0% | (94.1x slower) |
| `nix` | 2466.4 ± 34.6 | +30328.6% | (304.3x slower) |
| `lix` | 2424.6 ± 38.0 | +29812.8% | (299.1x slower) |
| `detsys` | 1925.9 ± 47.1 | +23660.0% | (237.6x slower) |
