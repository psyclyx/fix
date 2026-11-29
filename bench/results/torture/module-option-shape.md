| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.1 |  |  |
| `fix (warm)` | 5.5 ± 0.5 | +44.7% | (1.4x slower) |
| `fix (no-gc)` | 4.9 ± 0.4 | +29.6% |  |
| `fix (cold)` | 5.4 ± 0.4 | +42.7% | (1.4x slower) |
| `iets (inc)` | 3.6 ± 0.1 | -3.2% |  |
| `iets (warm)` | 7.3 ± 0.3 | +92.6% | (1.9x slower) |
| `iets (cold)` | 7.7 ± 0.6 | +103.0% | (2.0x slower) |
| `nix` | 24.8 ± 0.6 | +557.3% | (6.6x slower) |
| `lix` | 21.5 ± 1.4 | +470.3% | (5.7x slower) |
| `detsys` | 30.6 ± 0.8 | +712.5% | (8.1x slower) |
