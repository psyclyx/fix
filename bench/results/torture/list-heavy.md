| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.9 ± 0.4 |  |  |
| `fix (warm)` | 70.8 ± 1.2 | +1735.9% | (18.4x slower) |
| `fix (cold)` | 72.7 ± 1.5 | +1785.5% | (18.9x slower) |
| `iets (inc)` | 3.6 ± 0.2 | -6.6% |  |
| `iets (warm)` | 64.8 ± 0.3 | +1580.0% | (16.8x slower) |
| `iets (cold)` | 65.8 ± 3.3 | +1605.6% | (17.1x slower) |
| `nix` | 150.1 ± 1.4 | +3791.9% | (38.9x slower) |
| `lix` | 133.7 ± 1.4 | +3367.4% | (34.7x slower) |
| `detsys` | 208.3 ± 7.5 | +5301.0% | (54.0x slower) |
