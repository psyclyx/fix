| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.3 ± 0.4 |  |  |
| `fix (warm)` | 5.8 ± 0.4 | +34.4% | (1.3x slower) |
| `fix (no-gc)` | 6.2 ± 0.4 | +44.4% | (1.4x slower) |
| `fix (cold)` | 6.9 ± 1.1 | +59.4% | (1.6x slower) |
| `iets (inc)` | 3.8 ± 0.1 | -12.7% |  |
| `iets (warm)` | 48.3 ± 0.7 | +1022.9% | (11.2x slower) |
| `iets (cold)` | 48.1 ± 0.9 | +1019.4% | (11.2x slower) |
| `nix` | 644.6 ± 8.5 | +14894.2% | (149.9x slower) |
| `lix` | 611.1 ± 11.1 | +14115.1% | (142.2x slower) |
| `detsys` | 121.7 ± 2.5 | +2730.9% | (28.3x slower) |
