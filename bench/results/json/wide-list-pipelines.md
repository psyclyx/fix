| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.2 ± 0.2 |  |  |
| `fix (warm)` | 54.5 ± 1.9 | +1193.5% | (12.9x slower) |
| `fix (no-gc)` | 51.9 ± 1.2 | +1131.0% | (12.3x slower) |
| `fix (cold)` | 54.9 ± 3.4 | +1203.3% | (13.0x slower) |
| `iets (inc)` | 3.7 ± 0.3 | -12.9% |  |
| `iets (warm)` | 69.7 ± 2.6 | +1552.2% | (16.5x slower) |
| `iets (cold)` | 68.3 ± 1.1 | +1519.2% | (16.2x slower) |
| `nix` | 437.7 ± 16.5 | +10282.1% | (103.8x slower) |
| `lix` | 393.7 ± 5.5 | +9239.3% | (93.4x slower) |
| `detsys` | 99.2 ± 2.7 | +2252.3% | (23.5x slower) |
