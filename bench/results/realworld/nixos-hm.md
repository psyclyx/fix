| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 7.7 ± 0.2 |  |  |
| `fix (warm)` | 964.1 ± 38.3 | +12431.6% | (125.3x slower) |
| `fix (cold)` | 1006.2 ± 40.0 | +12978.4% | (130.8x slower) |
| `iets (inc)` | 19.6 ± 1.2 | +155.0% | (2.5x slower) |
| `iets (warm)` | 444.8 ± 3.1 | +5682.2% | (57.8x slower) |
| `iets (cold)` | 860.1 ± 23.1 | +11079.6% | (111.8x slower) |
| `nix` | 2846.3 ± 35.3 | +36896.4% | (370.0x slower) |
| `lix` | 2904.2 ± 24.6 | +37648.3% | (377.5x slower) |
| `detsys` | 2242.3 ± 17.7 | +29045.0% | (291.5x slower) |
