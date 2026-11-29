| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.2 |  |  |
| `fix (warm)` | 10.1 ± 0.7 | +163.8% | (2.6x slower) |
| `fix (no-gc)` | 9.9 ± 0.6 | +158.0% | (2.6x slower) |
| `fix (cold)` | 10.3 ± 0.7 | +167.9% | (2.7x slower) |
| `iets (inc)` | 3.8 ± 0.1 | -0.8% |  |
| `iets (warm)` | 9.7 ± 0.1 | +152.5% | (2.5x slower) |
| `iets (cold)` | 9.3 ± 0.4 | +143.8% | (2.4x slower) |
| `nix` | 28.4 ± 1.0 | +640.2% | (7.4x slower) |
| `lix` | 24.7 ± 0.8 | +544.0% | (6.4x slower) |
| `detsys` | 34.2 ± 0.4 | +791.7% | (8.9x slower) |
