| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 6.6 ± 0.2 |  |  |
| `fix (warm)` | 204.3 ± 8.9 | +3000.8% | (31.0x slower) |
| `fix (no-gc)` | 206.4 ± 12.7 | +3032.4% | (31.3x slower) |
| `fix (cold)` | 358.9 ± 42.5 | +5346.1% | (54.5x slower) |
| `iets (inc)` | 14.9 ± 0.5 | +126.5% | (2.3x slower) |
| `iets (warm)` | 226.2 ± 12.5 | +3333.0% | (34.3x slower) |
| `iets (cold)` | 444.2 ± 21.2 | +6640.7% | (67.4x slower) |
| `nix` | 1546.9 ± 41.4 | +23376.5% | (234.8x slower) |
| `lix` | 1568.6 ± 17.4 | +23704.7% | (238.0x slower) |
| `detsys` | 1175.7 ± 28.4 | +17742.0% | (178.4x slower) |
