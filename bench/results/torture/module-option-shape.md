| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.9 ± 0.2 |  |  |
| `fix (warm)` | 5.2 ± 0.3 | +33.8% | (1.3x slower) |
| `fix (no-gc)` | 4.9 ± 0.1 | +27.3% |  |
| `fix (cold)` | 5.2 ± 0.6 | +34.0% | (1.3x slower) |
| `iets (inc)` | 3.7 ± 0.2 | -5.1% |  |
| `iets (warm)` | 7.4 ± 0.3 | +92.4% | (1.9x slower) |
| `iets (cold)` | 7.5 ± 0.5 | +95.1% | (2.0x slower) |
| `nix` | 24.8 ± 0.8 | +541.6% | (6.4x slower) |
| `lix` | 20.3 ± 0.4 | +426.4% | (5.3x slower) |
| `detsys` | 31.0 ± 0.3 | +704.1% | (8.0x slower) |
