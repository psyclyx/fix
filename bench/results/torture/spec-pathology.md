| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.6 ± 0.3 |  |  |
| `fix (warm)` | 12.1 ± 0.4 | +230.6% | (3.3x slower) |
| `fix (no-gc)` | 11.8 ± 0.7 | +224.7% | (3.2x slower) |
| `fix (cold)` | 12.4 ± 0.3 | +238.6% | (3.4x slower) |
| `iets (inc)` | 3.7 ± 0.1 | +2.2% |  |
| `iets (warm)` | 17.8 ± 0.1 | +388.9% | (4.9x slower) |
| `iets (cold)` | 18.4 ± 0.4 | +403.5% | (5.0x slower) |
| `nix` | 58.5 ± 17.7 | +1504.8% | (16.0x slower) |
| `lix` | 44.3 ± 2.1 | +1115.0% | (12.1x slower) |
| `detsys` | 66.7 ± 1.3 | +1727.7% | (18.3x slower) |
