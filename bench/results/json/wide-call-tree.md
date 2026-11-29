| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.1 ± 0.2 |  |  |
| `fix (warm)` | 6.7 ± 0.5 | +61.7% | (1.6x slower) |
| `fix (no-gc)` | 6.6 ± 0.4 | +60.2% | (1.6x slower) |
| `fix (cold)` | 7.1 ± 0.4 | +73.1% | (1.7x slower) |
| `iets (inc)` | 3.7 ± 0.2 | -9.8% |  |
| `iets (warm)` | 48.9 ± 0.5 | +1085.0% | (11.9x slower) |
| `iets (cold)` | 49.0 ± 2.1 | +1086.6% | (11.9x slower) |
| `nix` | 641.3 ± 4.4 | +15434.9% | (155.3x slower) |
| `lix` | 606.9 ± 3.9 | +14602.6% | (147.0x slower) |
| `detsys` | 119.7 ± 2.3 | +2800.0% | (29.0x slower) |
