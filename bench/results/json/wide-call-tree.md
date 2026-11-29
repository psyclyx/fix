| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.0 ± 0.1 |  |  |
| `fix (warm)` | 6.7 ± 0.3 | +68.3% | (1.7x slower) |
| `fix (cold)` | 6.8 ± 0.4 | +71.1% | (1.7x slower) |
| `iets (inc)` | 3.7 ± 0.2 | -5.9% |  |
| `iets (warm)` | 49.5 ± 2.1 | +1150.1% | (12.5x slower) |
| `iets (cold)` | 48.5 ± 0.9 | +1125.6% | (12.3x slower) |
| `nix` | 649.2 ± 16.0 | +16305.2% | (164.1x slower) |
| `lix` | 609.4 ± 16.7 | +15299.6% | (154.0x slower) |
| `detsys` | 120.4 ± 3.1 | +2941.9% | (30.4x slower) |
