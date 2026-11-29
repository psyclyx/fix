| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.0 ± 0.3 |  |  |
| `fix (warm)` | 67.6 ± 2.7 | +1582.2% | (16.8x slower) |
| `fix (no-gc)` | 67.9 ± 1.3 | +1590.0% | (16.9x slower) |
| `fix (cold)` | 68.3 ± 2.4 | +1600.4% | (17.0x slower) |
| `iets (inc)` | 3.8 ± 0.1 | -6.4% |  |
| `iets (warm)` | 68.9 ± 1.5 | +1615.4% | (17.2x slower) |
| `iets (cold)` | 68.6 ± 1.6 | +1609.1% | (17.1x slower) |
| `nix` | 370.9 ± 6.0 | +9134.1% | (92.3x slower) |
| `lix` | 468.3 ± 2.9 | +11559.4% | (116.6x slower) |
| `detsys` | 521.6 ± 6.3 | +12887.5% | (129.9x slower) |
