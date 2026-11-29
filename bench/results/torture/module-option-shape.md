| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.0 ± 0.3 |  |  |
| `fix (warm)` | 5.4 ± 0.3 | +36.1% | (1.4x slower) |
| `fix (no-gc)` | 5.5 ± 0.3 | +38.5% | (1.4x slower) |
| `fix (cold)` | 5.4 ± 0.2 | +35.1% | (1.4x slower) |
| `iets (inc)` | 3.6 ± 0.1 | -9.1% |  |
| `iets (warm)` | 8.3 ± 1.0 | +108.0% | (2.1x slower) |
| `iets (cold)` | 7.7 ± 0.1 | +94.3% | (1.9x slower) |
| `nix` | 25.8 ± 4.0 | +549.0% | (6.5x slower) |
| `lix` | 20.9 ± 0.3 | +427.2% | (5.3x slower) |
| `detsys` | 30.3 ± 0.4 | +662.5% | (7.6x slower) |
