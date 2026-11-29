| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 9.5 ± 0.3 |  |  |
| `fix (warm)` | 17.8 ± 1.7 | +88.2% | (1.9x slower) |
| `fix (no-gc)` | 17.4 ± 0.4 | +84.5% | (1.8x slower) |
| `fix (cold)` | 17.8 ± 0.8 | +88.1% | (1.9x slower) |
| `iets (inc)` | 3.9 ± 0.3 | -58.9% | (2.4x faster) |
| `iets (warm)` | 10.2 ± 0.5 | +8.0% |  |
| `iets (cold)` | 10.2 ± 0.3 | +7.8% |  |
| `nix` | 39.7 ± 3.5 | +320.0% | (4.2x slower) |
| `lix` | 41.2 ± 2.0 | +335.5% | (4.4x slower) |
| `detsys` | 51.7 ± 2.1 | +447.2% | (5.5x slower) |
