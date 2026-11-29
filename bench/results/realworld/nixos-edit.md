| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 124.0 ± 3.3 |  |  |
| `fix (warm)` | 249.8 ± 10.6 | +101.5% | (2.0x slower) |
| `fix (no-gc)` | 237.2 ± 11.8 | +91.3% | (1.9x slower) |
| `fix (cold)` | 440.0 ± 8.5 | +254.9% | (3.5x slower) |
| `iets (inc)` | 308.4 ± 17.3 | +148.8% | (2.5x slower) |
| `iets (warm)` | 290.6 ± 7.8 | +134.4% | (2.3x slower) |
| `iets (cold)` | 663.5 ± 13.7 | +435.1% | (5.4x slower) |
| `nix` | 2008.8 ± 38.1 | +1520.1% | (16.2x slower) |
| `lix` | 1971.2 ± 24.6 | +1489.8% | (15.9x slower) |
| `detsys` | 1621.7 ± 13.8 | +1207.9% | (13.1x slower) |
