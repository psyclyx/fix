| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 9.2 ± 0.3 |  |  |
| `fix (warm)` | 15.6 ± 0.6 | +70.5% | (1.7x slower) |
| `fix (cold)` | 15.9 ± 0.5 | +73.6% | (1.7x slower) |
| `iets (inc)` | 3.7 ± 0.1 | -59.7% | (2.5x faster) |
| `iets (warm)` | 10.1 ± 0.2 | +9.8% |  |
| `iets (cold)` | 10.0 ± 0.4 | +8.7% |  |
| `nix` | 37.4 ± 0.6 | +308.4% | (4.1x slower) |
| `lix` | 43.0 ± 2.4 | +368.5% | (4.7x slower) |
| `detsys` | 53.3 ± 1.4 | +481.7% | (5.8x slower) |
