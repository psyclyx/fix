| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.9 ± 0.2 |  |  |
| `fix (warm)` | 50.1 ± 2.0 | +1181.9% | (12.8x slower) |
| `fix (no-gc)` | 51.1 ± 1.9 | +1208.1% | (13.1x slower) |
| `fix (cold)` | 52.9 ± 3.2 | +1254.2% | (13.5x slower) |
| `iets (inc)` | 3.9 ± 0.2 | 0.0% |  |
| `iets (warm)` | 40.6 ± 1.2 | +938.5% | (10.4x slower) |
| `iets (cold)` | 39.9 ± 1.6 | +920.0% | (10.2x slower) |
| `nix` | 63.5 ± 2.1 | +1524.5% | (16.2x slower) |
| `lix` | 80.1 ± 5.8 | +1949.7% | (20.5x slower) |
| `detsys` | 85.7 ± 12.5 | +2092.3% | (21.9x slower) |
