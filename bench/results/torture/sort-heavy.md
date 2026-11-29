| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.3 |  |  |
| `fix (warm)` | 68.8 ± 1.2 | +1717.7% | (18.2x slower) |
| `fix (no-gc)` | 68.1 ± 1.8 | +1699.2% | (18.0x slower) |
| `fix (cold)` | 70.2 ± 0.4 | +1756.3% | (18.6x slower) |
| `iets (inc)` | 3.8 ± 0.2 | +0.4% |  |
| `iets (warm)` | 68.4 ± 2.0 | +1708.8% | (18.1x slower) |
| `iets (cold)` | 68.7 ± 2.5 | +1717.4% | (18.2x slower) |
| `nix` | 371.1 ± 7.1 | +9709.1% | (98.1x slower) |
| `lix` | 465.4 ± 7.5 | +12202.9% | (123.0x slower) |
| `detsys` | 534.9 ± 10.0 | +14041.4% | (141.4x slower) |
