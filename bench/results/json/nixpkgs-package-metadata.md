| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 7.4 ± 0.2 |  |  |
| `fix (warm)` | 139.0 ± 16.5 | +1771.7% | (18.7x slower) |
| `fix (no-gc)` | 127.2 ± 1.4 | +1613.5% | (17.1x slower) |
| `fix (cold)` | 339.4 ± 17.8 | +4471.0% | (45.7x slower) |
| `iets (inc)` | 14.3 ± 0.5 | +92.3% | (1.9x slower) |
| `iets (warm)` | 146.8 ± 15.6 | +1876.9% | (19.8x slower) |
| `iets (cold)` | 299.0 ± 12.6 | +3926.6% | (40.3x slower) |
| `nix` | 1556.8 ± 27.1 | +20864.8% | (209.6x slower) |
| `lix` | 1903.9 ± 17.4 | +25538.4% | (256.4x slower) |
| `detsys` | 922.8 ± 38.9 | +12327.3% | (124.3x slower) |
