| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.3 ± 0.3 |  |  |
| `fix (warm)` | 62.9 ± 1.2 | +1354.8% | (14.5x slower) |
| `fix (no-gc)` | 61.8 ± 1.7 | +1329.6% | (14.3x slower) |
| `fix (cold)` | 63.8 ± 3.9 | +1373.9% | (14.7x slower) |
| `iets (inc)` | 3.7 ± 0.1 | -14.1% |  |
| `iets (warm)` | 68.6 ± 1.0 | +1486.6% | (15.9x slower) |
| `iets (cold)` | 68.7 ± 1.4 | +1487.3% | (15.9x slower) |
| `nix` | 445.2 ± 19.9 | +10190.9% | (102.9x slower) |
| `lix` | 396.8 ± 5.3 | +9072.6% | (91.7x slower) |
| `detsys` | 102.7 ± 2.1 | +2274.9% | (23.7x slower) |
