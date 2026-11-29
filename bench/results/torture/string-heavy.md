| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.1 ± 0.2 |  |  |
| `fix (warm)` | 37.7 ± 0.7 | +812.4% | (9.1x slower) |
| `fix (no-gc)` | 39.8 ± 2.6 | +864.0% | (9.6x slower) |
| `fix (cold)` | 39.4 ± 1.7 | +854.0% | (9.5x slower) |
| `iets (inc)` | 3.7 ± 0.1 | -11.5% |  |
| `iets (warm)` | 46.9 ± 2.1 | +1036.7% | (11.4x slower) |
| `iets (cold)` | 45.9 ± 1.6 | +1011.0% | (11.1x slower) |
| `nix` | 128.4 ± 1.4 | +3011.2% | (31.1x slower) |
| `lix` | 131.7 ± 1.1 | +3090.2% | (31.9x slower) |
| `detsys` | 110.4 ± 2.4 | +2574.2% | (26.7x slower) |
