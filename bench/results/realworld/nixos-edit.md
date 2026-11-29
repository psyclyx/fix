| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 130.9 ± 0.7 |  |  |
| `fix (warm)` | 251.8 ± 12.9 | +92.5% | (1.9x slower) |
| `fix (no-gc)` | 242.6 ± 13.1 | +85.4% | (1.9x slower) |
| `fix (cold)` | 429.3 ± 13.4 | +228.1% | (3.3x slower) |
| `iets (inc)` | 304.4 ± 17.5 | +132.7% | (2.3x slower) |
| `iets (warm)` | 292.5 ± 12.2 | +123.5% | (2.2x slower) |
| `iets (cold)` | 640.4 ± 12.3 | +389.4% | (4.9x slower) |
| `nix` | 2016.7 ± 45.1 | +1441.1% | (15.4x slower) |
| `lix` | 1958.0 ± 20.0 | +1396.2% | (15.0x slower) |
| `detsys` | 1611.1 ± 17.1 | +1131.1% | (12.3x slower) |
