| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.9 ± 0.3 |  |  |
| `fix (warm)` | 124.7 ± 1.7 | +3084.4% | (31.8x slower) |
| `fix (no-gc)` | 127.4 ± 4.8 | +3155.3% | (32.6x slower) |
| `fix (cold)` | 124.0 ± 2.0 | +3067.1% | (31.7x slower) |
| `iets (inc)` | 3.8 ± 0.2 | -3.8% |  |
| `iets (warm)` | 79.9 ± 1.3 | +1941.2% | (20.4x slower) |
| `iets (cold)` | 81.4 ± 1.9 | +1979.2% | (20.8x slower) |
| `nix` | 329.7 ± 2.4 | +8323.0% | (84.2x slower) |
| `lix` | 311.5 ± 10.9 | +7858.0% | (79.6x slower) |
| `detsys` | 494.3 ± 18.7 | +12525.6% | (126.3x slower) |
