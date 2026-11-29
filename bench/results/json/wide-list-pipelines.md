| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.3 ± 0.5 |  |  |
| `fix (warm)` | 83.1 ± 13.9 | +1847.5% | (19.5x slower) |
| `fix (no-gc)` | 92.7 ± 17.7 | +2072.8% | (21.7x slower) |
| `fix (cold)` | 80.4 ± 3.0 | +1784.9% | (18.8x slower) |
| `iets (inc)` | 4.0 ± 0.7 | -5.7% |  |
| `iets (warm)` | 69.8 ± 0.8 | +1536.6% | (16.4x slower) |
| `iets (cold)` | 69.5 ± 0.4 | +1528.7% | (16.3x slower) |
| `nix` | 436.9 ± 4.3 | +10140.8% | (102.4x slower) |
| `lix` | 397.0 ± 5.8 | +9205.1% | (93.1x slower) |
| `detsys` | 106.1 ± 1.4 | +2387.5% | (24.9x slower) |
