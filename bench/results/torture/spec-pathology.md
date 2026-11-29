| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.2 |  |  |
| `fix (warm)` | 12.8 ± 0.4 | +235.7% | (3.4x slower) |
| `fix (no-gc)` | 12.7 ± 0.6 | +234.2% | (3.3x slower) |
| `fix (cold)` | 13.4 ± 0.5 | +250.3% | (3.5x slower) |
| `iets (inc)` | 3.7 ± 0.2 | -1.6% |  |
| `iets (warm)` | 17.5 ± 0.3 | +360.5% | (4.6x slower) |
| `iets (cold)` | 17.9 ± 0.1 | +370.2% | (4.7x slower) |
| `nix` | 53.5 ± 2.5 | +1303.0% | (14.0x slower) |
| `lix` | 46.7 ± 1.2 | +1126.3% | (12.3x slower) |
| `detsys` | 66.4 ± 0.6 | +1643.5% | (17.4x slower) |
