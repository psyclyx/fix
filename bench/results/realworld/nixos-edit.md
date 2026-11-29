| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 134.3 ± 6.2 |  |  |
| `fix (warm)` | 520.7 ± 23.6 | +287.9% | (3.9x slower) |
| `fix (no-gc)` | 489.2 ± 12.0 | +264.4% | (3.6x slower) |
| `fix (cold)` | 639.6 ± 38.6 | +376.4% | (4.8x slower) |
| `iets (inc)` | 304.7 ± 11.3 | +127.0% | (2.3x slower) |
| `iets (warm)` | 301.1 ± 5.3 | +124.3% | (2.2x slower) |
| `iets (cold)` | 659.4 ± 12.4 | +391.1% | (4.9x slower) |
| `nix` | 2027.6 ± 42.3 | +1410.3% | (15.1x slower) |
| `lix` | 1969.8 ± 11.9 | +1367.3% | (14.7x slower) |
| `detsys` | 1632.1 ± 15.8 | +1115.7% | (12.2x slower) |
