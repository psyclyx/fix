| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 8.8 ± 0.5 |  |  |
| `fix (warm)` | 359.9 ± 23.0 | +3968.4% | (40.7x slower) |
| `fix (no-gc)` | 361.3 ± 12.4 | +3984.1% | (40.8x slower) |
| `fix (cold)` | 613.3 ± 22.0 | +6833.5% | (69.3x slower) |
| `iets (inc)` | 21.1 ± 0.5 | +138.2% | (2.4x slower) |
| `iets (warm)` | 441.0 ± 5.8 | +4885.9% | (49.9x slower) |
| `iets (cold)` | 864.8 ± 13.4 | +9676.8% | (97.8x slower) |
| `nix` | 2822.0 ± 32.8 | +31802.5% | (319.0x slower) |
| `lix` | 2921.8 ± 46.1 | +32930.8% | (330.3x slower) |
| `detsys` | 2249.2 ± 14.1 | +25326.7% | (254.3x slower) |
