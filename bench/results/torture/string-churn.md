| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.6 ± 0.3 |  |  |
| `fix (warm)` | 166.5 ± 3.0 | +4578.7% | (46.8x slower) |
| `fix (no-gc)` | 163.3 ± 2.4 | +4487.9% | (45.9x slower) |
| `fix (cold)` | 160.9 ± 3.1 | +4419.2% | (45.2x slower) |
| `iets (inc)` | 3.8 ± 0.1 | +7.7% |  |
| `iets (warm)` | 343.8 ± 16.4 | +9559.5% | (96.6x slower) |
| `iets (cold)` | 332.4 ± 3.7 | +9239.3% | (93.4x slower) |
| `nix` | 400.3 ± 16.1 | +11146.7% | (112.5x slower) |
| `lix` | 384.8 ± 2.1 | +10711.1% | (108.1x slower) |
| `detsys` | 461.4 ± 1.7 | +12862.1% | (129.6x slower) |
