| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.7 ± 0.2 |  |  |
| `fix (warm)` | 119.0 ± 1.6 | +3146.9% | (32.5x slower) |
| `fix (no-gc)` | 120.1 ± 1.7 | +3176.2% | (32.8x slower) |
| `fix (cold)` | 120.0 ± 1.8 | +3174.8% | (32.7x slower) |
| `iets (inc)` | 3.9 ± 0.4 | +5.5% |  |
| `iets (warm)` | 80.4 ± 0.9 | +2094.8% | (21.9x slower) |
| `iets (cold)` | 79.2 ± 1.3 | +2059.5% | (21.6x slower) |
| `nix` | 327.5 ± 6.2 | +8834.6% | (89.3x slower) |
| `lix` | 303.9 ± 1.3 | +8192.1% | (82.9x slower) |
| `detsys` | 491.6 ± 14.7 | +13311.7% | (134.1x slower) |
