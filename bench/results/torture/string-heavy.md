| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.1 ± 0.1 |  |  |
| `fix (warm)` | 36.8 ± 1.9 | +800.2% | (9.0x slower) |
| `fix (no-gc)` | 36.1 ± 1.7 | +782.7% | (8.8x slower) |
| `fix (cold)` | 37.0 ± 2.1 | +805.4% | (9.1x slower) |
| `iets (inc)` | 3.8 ± 0.2 | -7.8% |  |
| `iets (warm)` | 46.8 ± 1.9 | +1046.8% | (11.5x slower) |
| `iets (cold)` | 47.6 ± 1.8 | +1064.4% | (11.6x slower) |
| `nix` | 128.6 ± 0.6 | +3047.1% | (31.5x slower) |
| `lix` | 131.6 ± 1.6 | +3122.2% | (32.2x slower) |
| `detsys` | 111.4 ± 2.5 | +2628.0% | (27.3x slower) |
