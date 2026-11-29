| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 6.5 ± 0.4 |  |  |
| `fix (warm)` | 681.7 ± 21.3 | +10370.3% | (104.7x slower) |
| `fix (no-gc)` | 699.2 ± 13.6 | +10637.9% | (107.4x slower) |
| `fix (cold)` | 918.2 ± 18.9 | +14001.9% | (141.0x slower) |
| `iets (inc)` | 15.2 ± 0.5 | +133.2% | (2.3x slower) |
| `iets (warm)` | 243.0 ± 3.7 | +3632.0% | (37.3x slower) |
| `iets (cold)` | 438.1 ± 14.0 | +6627.8% | (67.3x slower) |
| `nix` | 1537.7 ± 32.5 | +23516.9% | (236.2x slower) |
| `lix` | 1587.4 ± 6.8 | +24279.6% | (243.8x slower) |
| `detsys` | 1171.9 ± 33.3 | +17897.8% | (180.0x slower) |
