| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.2 |  |  |
| `fix (warm)` | 12.8 ± 0.4 | +235.1% | (3.4x slower) |
| `fix (cold)` | 13.3 ± 0.5 | +247.1% | (3.5x slower) |
| `iets (inc)` | 3.6 ± 0.1 | -6.4% |  |
| `iets (warm)` | 17.9 ± 0.4 | +367.9% | (4.7x slower) |
| `iets (cold)` | 17.7 ± 0.7 | +364.5% | (4.6x slower) |
| `nix` | 53.9 ± 4.4 | +1312.2% | (14.1x slower) |
| `lix` | 44.2 ± 1.0 | +1058.1% | (11.6x slower) |
| `detsys` | 66.3 ± 1.6 | +1635.1% | (17.4x slower) |
