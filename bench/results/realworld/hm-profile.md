| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 6.8 ± 0.5 |  |  |
| `fix (warm)` | 197.3 ± 4.5 | +2789.4% | (28.9x slower) |
| `fix (no-gc)` | 203.0 ± 8.9 | +2872.6% | (29.7x slower) |
| `fix (cold)` | 364.1 ± 53.1 | +5231.1% | (53.3x slower) |
| `iets (inc)` | 15.1 ± 0.7 | +121.8% | (2.2x slower) |
| `iets (warm)` | 240.7 ± 3.2 | +3424.6% | (35.2x slower) |
| `iets (cold)` | 443.8 ± 18.3 | +6398.4% | (65.0x slower) |
| `nix` | 1532.9 ± 21.2 | +22345.6% | (224.5x slower) |
| `lix` | 1575.6 ± 22.1 | +22970.5% | (230.7x slower) |
| `detsys` | 1178.4 ± 38.4 | +17154.3% | (172.5x slower) |
