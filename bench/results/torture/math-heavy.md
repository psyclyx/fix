| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.2 |  |  |
| `fix (warm)` | 303.5 ± 9.0 | +7881.7% | (79.8x slower) |
| `fix (cold)` | 302.9 ± 1.8 | +7865.4% | (79.7x slower) |
| `iets (inc)` | 3.7 ± 0.1 | -4.0% |  |
| `iets (warm)` | 522.9 ± 12.1 | +13649.6% | (137.5x slower) |
| `iets (cold)` | 507.4 ± 3.3 | +13242.9% | (133.4x slower) |
| `nix` | 1297.5 ± 17.8 | +34017.8% | (341.2x slower) |
| `lix` | 1145.4 ± 13.6 | +30018.7% | (301.2x slower) |
| `detsys` | 1925.9 ± 17.9 | +50541.3% | (506.4x slower) |
