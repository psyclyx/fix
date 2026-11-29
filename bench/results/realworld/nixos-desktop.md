| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 8.5 ± 0.3 |  |  |
| `fix (warm)` | 367.7 ± 16.5 | +4225.5% | (43.3x slower) |
| `fix (no-gc)` | 352.1 ± 8.3 | +4041.8% | (41.4x slower) |
| `fix (cold)` | 559.5 ± 50.2 | +6481.0% | (65.8x slower) |
| `iets (inc)` | 27.5 ± 1.1 | +223.1% | (3.2x slower) |
| `iets (warm)` | 401.3 ± 14.5 | +4620.7% | (47.2x slower) |
| `iets (cold)` | 763.2 ± 10.7 | +8877.8% | (89.8x slower) |
| `nix` | 2487.4 ± 47.5 | +29158.3% | (292.6x slower) |
| `lix` | 2412.5 ± 22.5 | +28277.5% | (283.8x slower) |
| `detsys` | 1949.8 ± 9.3 | +22834.4% | (229.3x slower) |
