| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.0 ± 0.2 |  |  |
| `fix (warm)` | 216.6 ± 4.7 | +5324.6% | (54.2x slower) |
| `fix (no-gc)` | 217.1 ± 7.1 | +5336.8% | (54.4x slower) |
| `fix (cold)` | 214.8 ± 3.2 | +5280.1% | (53.8x slower) |
| `iets (inc)` | 3.7 ± 0.3 | -6.2% |  |
| `iets (warm)` | 337.8 ± 3.6 | +8360.9% | (84.6x slower) |
| `iets (cold)` | 340.9 ± 6.5 | +8438.3% | (85.4x slower) |
| `nix` | 396.4 ± 5.3 | +9828.7% | (99.3x slower) |
| `lix` | 392.4 ± 3.0 | +9728.1% | (98.3x slower) |
| `detsys` | 469.2 ± 7.0 | +11651.0% | (117.5x slower) |
