| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.7 ± 0.2 |  |  |
| `fix (warm)` | 26.6 ± 0.8 | +610.5% | (7.1x slower) |
| `fix (no-gc)` | 27.3 ± 1.3 | +628.5% | (7.3x slower) |
| `fix (cold)` | 27.8 ± 1.3 | +642.5% | (7.4x slower) |
| `iets (inc)` | 3.7 ± 0.1 | -0.8% |  |
| `iets (warm)` | 38.9 ± 1.8 | +937.1% | (10.4x slower) |
| `iets (cold)` | 41.3 ± 0.9 | +1000.7% | (11.0x slower) |
| `nix` | 63.8 ± 1.7 | +1602.8% | (17.0x slower) |
| `lix` | 78.6 ± 3.9 | +1995.5% | (21.0x slower) |
| `detsys` | 76.6 ± 0.7 | +1942.5% | (20.4x slower) |
