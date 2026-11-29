| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 9.4 ± 0.2 |  |  |
| `fix (warm)` | 16.1 ± 0.3 | +71.3% | (1.7x slower) |
| `fix (no-gc)` | 16.4 ± 0.6 | +75.5% | (1.8x slower) |
| `fix (cold)` | 16.2 ± 0.5 | +72.6% | (1.7x slower) |
| `iets (inc)` | 3.7 ± 0.2 | -60.2% | (2.5x faster) |
| `iets (warm)` | 10.5 ± 0.3 | +11.9% |  |
| `iets (cold)` | 10.1 ± 0.4 | +7.8% |  |
| `nix` | 40.1 ± 6.0 | +328.1% | (4.3x slower) |
| `lix` | 41.6 ± 0.7 | +343.6% | (4.4x slower) |
| `detsys` | 53.0 ± 1.4 | +465.1% | (5.7x slower) |
