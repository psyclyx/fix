| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 8.1 ± 0.6 |  |  |
| `fix (warm)` | 287.4 ± 47.5 | +3465.1% | (35.7x slower) |
| `fix (no-gc)` | 246.8 ± 8.8 | +2961.8% | (30.6x slower) |
| `fix (cold)` | 430.2 ± 16.4 | +5236.7% | (53.4x slower) |
| `iets (inc)` | 19.5 ± 0.8 | +141.9% | (2.4x slower) |
| `iets (warm)` | 296.7 ± 7.1 | +3580.7% | (36.8x slower) |
| `iets (cold)` | 648.1 ± 22.7 | +7939.8% | (80.4x slower) |
| `nix` | 2038.9 ± 37.6 | +25192.5% | (252.9x slower) |
| `lix` | 1961.1 ± 8.1 | +24226.9% | (243.3x slower) |
| `detsys` | 1621.6 ± 14.6 | +20015.8% | (201.2x slower) |
