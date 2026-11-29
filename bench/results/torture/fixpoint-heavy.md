| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.6 ± 0.1 |  |  |
| `fix (warm)` | 9.4 ± 0.5 | +163.3% | (2.6x slower) |
| `fix (no-gc)` | 9.4 ± 0.8 | +164.4% | (2.6x slower) |
| `fix (cold)` | 9.4 ± 0.4 | +163.1% | (2.6x slower) |
| `iets (inc)` | 3.8 ± 0.1 | +5.7% |  |
| `iets (warm)` | 9.6 ± 0.3 | +170.9% | (2.7x slower) |
| `iets (cold)` | 9.5 ± 0.6 | +166.7% | (2.7x slower) |
| `nix` | 27.0 ± 1.7 | +657.6% | (7.6x slower) |
| `lix` | 24.8 ± 0.6 | +596.0% | (7.0x slower) |
| `detsys` | 34.2 ± 0.8 | +859.3% | (9.6x slower) |
