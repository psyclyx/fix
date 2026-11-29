| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 7.2 ± 0.2 |  |  |
| `fix (warm)` | 512.6 ± 46.2 | +7034.7% | (71.3x slower) |
| `fix (cold)` | 628.6 ± 37.9 | +8647.9% | (87.5x slower) |
| `iets (inc)` | 18.2 ± 1.5 | +152.8% | (2.5x slower) |
| `iets (warm)` | 284.2 ± 2.5 | +3854.7% | (39.5x slower) |
| `iets (cold)` | 639.3 ± 14.0 | +8797.8% | (89.0x slower) |
| `nix` | 1975.9 ± 48.2 | +27399.0% | (275.0x slower) |
| `lix` | 1958.8 ± 12.6 | +27160.5% | (272.6x slower) |
| `detsys` | 1524.6 ± 24.2 | +21119.0% | (212.2x slower) |
