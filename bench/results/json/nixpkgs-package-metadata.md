| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 8.0 ± 1.7 |  |  |
| `fix (warm)` | 128.7 ± 5.7 | +1501.7% | (16.0x slower) |
| `fix (no-gc)` | 124.8 ± 4.9 | +1453.2% | (15.5x slower) |
| `fix (cold)` | 329.2 ± 5.5 | +3995.9% | (41.0x slower) |
| `iets (inc)` | 13.7 ± 0.4 | +69.9% | (1.7x slower) |
| `iets (warm)` | 136.9 ± 3.1 | +1602.8% | (17.0x slower) |
| `iets (cold)` | 306.5 ± 14.0 | +3713.4% | (38.1x slower) |
| `nix` | 1586.7 ± 45.3 | +19642.4% | (197.4x slower) |
| `lix` | 1924.7 ± 17.4 | +23848.3% | (239.5x slower) |
| `detsys` | 912.9 ± 20.8 | +11258.1% | (113.6x slower) |
