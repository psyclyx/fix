| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 8.1 ± 0.3 |  |  |
| `fix (warm)` | 789.1 ± 16.7 | +9635.8% | (97.4x slower) |
| `fix (no-gc)` | 774.2 ± 28.8 | +9452.3% | (95.5x slower) |
| `fix (cold)` | 875.6 ± 23.2 | +10703.1% | (108.0x slower) |
| `iets (inc)` | 30.3 ± 2.4 | +274.3% | (3.7x slower) |
| `iets (warm)` | 371.0 ± 12.4 | +4477.9% | (45.8x slower) |
| `iets (cold)` | 769.4 ± 18.4 | +9392.7% | (94.9x slower) |
| `nix` | 2489.7 ± 31.3 | +30618.0% | (307.2x slower) |
| `lix` | 2437.7 ± 16.3 | +29975.4% | (300.8x slower) |
| `detsys` | 1951.5 ± 32.1 | +23977.5% | (240.8x slower) |
