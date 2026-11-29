| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 6.1 ± 0.5 |  |  |
| `fix (warm)` | 685.3 ± 9.5 | +11126.8% | (112.3x slower) |
| `fix (cold)` | 889.4 ± 10.6 | +14469.4% | (145.7x slower) |
| `iets (inc)` | 15.0 ± 0.3 | +145.2% | (2.5x slower) |
| `iets (warm)` | 240.0 ± 24.3 | +3831.5% | (39.3x slower) |
| `iets (cold)` | 431.4 ± 12.9 | +6966.3% | (70.7x slower) |
| `nix` | 1512.3 ± 13.8 | +24674.5% | (247.7x slower) |
| `lix` | 1563.6 ± 7.5 | +25513.9% | (256.1x slower) |
| `detsys` | 1177.4 ± 28.6 | +19186.9% | (192.9x slower) |
