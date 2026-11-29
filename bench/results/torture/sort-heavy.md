| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.1 ± 0.3 |  |  |
| `fix (warm)` | 82.6 ± 1.9 | +1896.6% | (20.0x slower) |
| `fix (no-gc)` | 83.9 ± 2.6 | +1927.2% | (20.3x slower) |
| `fix (cold)` | 83.0 ± 1.1 | +1905.9% | (20.1x slower) |
| `iets (inc)` | 3.7 ± 0.2 | -10.0% |  |
| `iets (warm)` | 67.4 ± 0.7 | +1528.8% | (16.3x slower) |
| `iets (cold)` | 68.2 ± 1.7 | +1546.9% | (16.5x slower) |
| `nix` | 368.8 ± 2.4 | +8811.9% | (89.1x slower) |
| `lix` | 469.0 ± 4.0 | +11234.0% | (113.3x slower) |
| `detsys` | 540.3 ± 10.5 | +12954.9% | (130.5x slower) |
