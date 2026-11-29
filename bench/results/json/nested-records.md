| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 8.9 ± 0.4 |  |  |
| `fix (warm)` | 16.0 ± 0.5 | +80.3% | (1.8x slower) |
| `fix (no-gc)` | 15.7 ± 1.2 | +76.2% | (1.8x slower) |
| `fix (cold)` | 16.1 ± 0.6 | +80.8% | (1.8x slower) |
| `iets (inc)` | 3.8 ± 0.2 | -56.9% | (2.3x faster) |
| `iets (warm)` | 10.0 ± 0.2 | +11.9% |  |
| `iets (cold)` | 10.6 ± 0.4 | +19.0% |  |
| `nix` | 41.6 ± 8.3 | +366.8% | (4.7x slower) |
| `lix` | 42.0 ± 0.2 | +372.3% | (4.7x slower) |
| `detsys` | 53.2 ± 2.0 | +497.7% | (6.0x slower) |
