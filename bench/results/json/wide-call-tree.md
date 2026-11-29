| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.3 ± 0.8 |  |  |
| `fix (warm)` | 6.9 ± 0.1 | +60.6% | (1.6x slower) |
| `fix (no-gc)` | 6.8 ± 0.5 | +57.4% | (1.6x slower) |
| `fix (cold)` | 7.0 ± 0.3 | +63.2% | (1.6x slower) |
| `iets (inc)` | 3.8 ± 0.1 | -11.8% |  |
| `iets (warm)` | 49.5 ± 2.3 | +1053.1% | (11.5x slower) |
| `iets (cold)` | 49.2 ± 0.7 | +1046.7% | (11.5x slower) |
| `nix` | 649.7 ± 6.2 | +15032.3% | (151.3x slower) |
| `lix` | 613.1 ± 11.2 | +14178.3% | (142.8x slower) |
| `detsys` | 121.1 ± 0.8 | +2720.4% | (28.2x slower) |
