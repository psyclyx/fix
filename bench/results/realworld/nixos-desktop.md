| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 8.3 ± 0.6 |  |  |
| `fix (warm)` | 355.0 ± 33.0 | +4156.6% | (42.6x slower) |
| `fix (no-gc)` | 349.6 ± 23.1 | +4091.9% | (41.9x slower) |
| `fix (cold)` | 519.0 ± 18.0 | +6123.5% | (62.2x slower) |
| `iets (inc)` | 27.6 ± 1.3 | +231.3% | (3.3x slower) |
| `iets (warm)` | 392.2 ± 12.4 | +4603.6% | (47.0x slower) |
| `iets (cold)` | 765.6 ± 16.6 | +9081.1% | (91.8x slower) |
| `nix` | 2490.8 ± 49.4 | +29769.2% | (298.7x slower) |
| `lix` | 2407.4 ± 15.9 | +28768.8% | (288.7x slower) |
| `detsys` | 1953.7 ± 43.4 | +23327.8% | (234.3x slower) |
