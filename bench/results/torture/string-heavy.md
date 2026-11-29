| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.1 ± 0.3 |  |  |
| `fix (warm)` | 39.2 ± 1.6 | +866.4% | (9.7x slower) |
| `fix (cold)` | 40.2 ± 1.4 | +890.7% | (9.9x slower) |
| `iets (inc)` | 3.7 ± 0.2 | -9.7% |  |
| `iets (warm)` | 47.2 ± 1.1 | +1063.4% | (11.6x slower) |
| `iets (cold)` | 45.8 ± 1.9 | +1030.0% | (11.3x slower) |
| `nix` | 126.8 ± 1.0 | +3029.7% | (31.3x slower) |
| `lix` | 129.7 ± 2.2 | +3099.0% | (32.0x slower) |
| `detsys` | 109.1 ± 1.5 | +2590.9% | (26.9x slower) |
