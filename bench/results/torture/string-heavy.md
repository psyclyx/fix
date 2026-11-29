| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.6 ± 0.2 |  |  |
| `fix (warm)` | 30.9 ± 1.0 | +751.1% | (8.5x slower) |
| `fix (no-gc)` | 30.4 ± 1.1 | +738.0% | (8.4x slower) |
| `fix (cold)` | 30.7 ± 1.9 | +743.9% | (8.4x slower) |
| `iets (inc)` | 3.7 ± 0.2 | +2.5% |  |
| `iets (warm)` | 47.6 ± 1.6 | +1211.3% | (13.1x slower) |
| `iets (cold)` | 45.6 ± 2.2 | +1156.1% | (12.6x slower) |
| `nix` | 128.8 ± 1.4 | +3444.2% | (35.4x slower) |
| `lix` | 131.1 ± 2.7 | +3507.5% | (36.1x slower) |
| `detsys` | 112.8 ± 7.1 | +3005.9% | (31.1x slower) |
