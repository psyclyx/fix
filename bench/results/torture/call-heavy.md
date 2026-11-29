| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.7 ± 0.1 |  |  |
| `fix (warm)` | 91.2 ± 0.7 | +2383.6% | (24.8x slower) |
| `fix (no-gc)` | 92.3 ± 5.0 | +2415.2% | (25.2x slower) |
| `fix (cold)` | 90.6 ± 0.7 | +2368.3% | (24.7x slower) |
| `iets (inc)` | 3.9 ± 0.1 | +5.0% |  |
| `iets (warm)` | 80.4 ± 1.2 | +2091.1% | (21.9x slower) |
| `iets (cold)` | 80.5 ± 1.5 | +2092.8% | (21.9x slower) |
| `nix` | 326.1 ± 4.4 | +8784.1% | (88.8x slower) |
| `lix` | 304.3 ± 2.3 | +8188.9% | (82.9x slower) |
| `detsys` | 479.9 ± 16.5 | +12973.4% | (130.7x slower) |
