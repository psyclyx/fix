| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.0 ± 0.3 |  |  |
| `fix (warm)` | 72.4 ± 1.2 | +1731.4% | (18.3x slower) |
| `fix (no-gc)` | 72.8 ± 0.8 | +1740.1% | (18.4x slower) |
| `fix (cold)` | 73.9 ± 1.8 | +1770.0% | (18.7x slower) |
| `iets (inc)` | 3.7 ± 0.1 | -6.5% |  |
| `iets (warm)` | 66.0 ± 3.2 | +1568.8% | (16.7x slower) |
| `iets (cold)` | 64.4 ± 0.8 | +1527.8% | (16.3x slower) |
| `nix` | 152.8 ± 1.3 | +3764.1% | (38.6x slower) |
| `lix` | 137.6 ± 3.6 | +3379.3% | (34.8x slower) |
| `detsys` | 213.9 ± 6.4 | +5308.7% | (54.1x slower) |
