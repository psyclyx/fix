| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.9 ± 0.1 |  |  |
| `fix (warm)` | 4.3 ± 0.1 | +10.9% |  |
| `fix (no-gc)` | 4.7 ± 0.1 | +19.7% |  |
| `fix (cold)` | 5.0 ± 0.2 | +28.0% |  |
| `iets (inc)` | 3.7 ± 0.1 | -6.6% |  |
| `iets (warm)` | 78.1 ± 0.8 | +1893.2% | (19.9x slower) |
| `iets (cold)` | 78.1 ± 0.9 | +1894.9% | (19.9x slower) |
| `nix` | 466.6 ± 11.1 | +11813.7% | (119.1x slower) |
| `lix` | 404.9 ± 4.6 | +10238.1% | (103.4x slower) |
| `detsys` | 617.1 ± 5.8 | +15657.3% | (157.6x slower) |
