| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.6 ± 0.2 |  |  |
| `fix (warm)` | 46.7 ± 0.9 | +1180.3% | (12.8x slower) |
| `fix (no-gc)` | 45.9 ± 1.3 | +1159.0% | (12.6x slower) |
| `fix (cold)` | 49.4 ± 6.2 | +1255.0% | (13.6x slower) |
| `iets (inc)` | 3.9 ± 0.2 | +5.7% |  |
| `iets (warm)` | 66.2 ± 3.0 | +1714.3% | (18.1x slower) |
| `iets (cold)` | 65.3 ± 0.8 | +1690.6% | (17.9x slower) |
| `nix` | 161.4 ± 19.9 | +4325.7% | (44.3x slower) |
| `lix` | 136.1 ± 1.9 | +3630.1% | (37.3x slower) |
| `detsys` | 209.9 ± 2.0 | +5654.6% | (57.5x slower) |
