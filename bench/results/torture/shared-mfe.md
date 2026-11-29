| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.2 |  |  |
| `fix (warm)` | 4.6 ± 0.1 | +22.0% |  |
| `fix (no-gc)` | 4.6 ± 0.3 | +21.6% |  |
| `fix (cold)` | 4.9 ± 0.4 | +29.7% |  |
| `iets (inc)` | 3.8 ± 0.2 | +0.3% |  |
| `iets (warm)` | 78.8 ± 2.9 | +1994.1% | (20.9x slower) |
| `iets (cold)` | 77.2 ± 0.9 | +1950.7% | (20.5x slower) |
| `nix` | 463.4 ± 7.7 | +12206.7% | (123.1x slower) |
| `lix` | 407.4 ± 7.6 | +10719.2% | (108.2x slower) |
| `detsys` | 616.0 ± 2.2 | +16259.3% | (163.6x slower) |
