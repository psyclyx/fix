| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 7.6 ± 0.3 |  |  |
| `fix (warm)` | 234.8 ± 11.2 | +2995.8% | (31.0x slower) |
| `fix (no-gc)` | 246.7 ± 10.9 | +3152.4% | (32.5x slower) |
| `fix (cold)` | 459.7 ± 17.4 | +5961.5% | (60.6x slower) |
| `iets (inc)` | 19.1 ± 0.4 | +151.8% | (2.5x slower) |
| `iets (warm)` | 284.8 ± 11.1 | +3655.3% | (37.6x slower) |
| `iets (cold)` | 670.6 ± 22.5 | +8742.3% | (88.4x slower) |
| `nix` | 2025.2 ± 41.5 | +26602.2% | (267.0x slower) |
| `lix` | 1949.3 ± 28.0 | +25600.6% | (257.0x slower) |
| `detsys` | 1608.7 ± 19.2 | +21110.0% | (212.1x slower) |
