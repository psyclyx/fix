| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.9 ± 0.7 |  |  |
| `fix (warm)` | 9.8 ± 0.3 | +152.7% | (2.5x slower) |
| `fix (no-gc)` | 9.9 ± 0.3 | +155.7% | (2.6x slower) |
| `fix (cold)` | 10.6 ± 0.3 | +172.7% | (2.7x slower) |
| `iets (inc)` | 3.8 ± 0.1 | -1.2% |  |
| `iets (warm)` | 18.1 ± 0.2 | +365.4% | (4.7x slower) |
| `iets (cold)` | 18.0 ± 0.3 | +364.5% | (4.6x slower) |
| `nix` | 51.9 ± 1.9 | +1236.7% | (13.4x slower) |
| `lix` | 44.2 ± 0.8 | +1040.0% | (11.4x slower) |
| `detsys` | 66.1 ± 2.6 | +1602.6% | (17.0x slower) |
