| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.2 |  |  |
| `fix (warm)` | 7.6 ± 0.6 | +102.3% | (2.0x slower) |
| `fix (no-gc)` | 8.0 ± 0.2 | +114.0% | (2.1x slower) |
| `fix (cold)` | 8.4 ± 0.2 | +123.0% | (2.2x slower) |
| `iets (inc)` | 3.6 ± 0.1 | -3.8% |  |
| `iets (warm)` | 10.1 ± 1.0 | +168.4% | (2.7x slower) |
| `iets (cold)` | 9.7 ± 0.6 | +157.4% | (2.6x slower) |
| `nix` | 28.0 ± 0.9 | +647.1% | (7.5x slower) |
| `lix` | 24.4 ± 0.5 | +550.6% | (6.5x slower) |
| `detsys` | 34.1 ± 0.3 | +808.6% | (9.1x slower) |
