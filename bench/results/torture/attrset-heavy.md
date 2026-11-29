| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.7 ± 0.7 |  |  |
| `fix (warm)` | 26.8 ± 0.8 | +625.2% | (7.3x slower) |
| `fix (no-gc)` | 27.3 ± 0.5 | +640.2% | (7.4x slower) |
| `fix (cold)` | 27.6 ± 0.5 | +647.6% | (7.5x slower) |
| `iets (inc)` | 3.8 ± 0.2 | +3.9% |  |
| `iets (warm)` | 43.6 ± 7.4 | +1082.4% | (11.8x slower) |
| `iets (cold)` | 39.1 ± 2.7 | +958.0% | (10.6x slower) |
| `nix` | 62.8 ± 0.9 | +1601.9% | (17.0x slower) |
| `lix` | 76.6 ± 0.9 | +1975.7% | (20.8x slower) |
| `detsys` | 83.3 ± 8.1 | +2156.1% | (22.6x slower) |
