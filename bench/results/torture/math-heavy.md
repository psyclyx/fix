| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.9 ± 0.2 |  |  |
| `fix (warm)` | 303.0 ± 3.1 | +7645.1% | (77.5x slower) |
| `fix (no-gc)` | 301.9 ± 1.8 | +7617.5% | (77.2x slower) |
| `fix (cold)` | 303.0 ± 1.6 | +7645.1% | (77.5x slower) |
| `iets (inc)` | 4.6 ± 2.7 | +18.6% |  |
| `iets (warm)` | 514.4 ± 6.8 | +13049.2% | (131.5x slower) |
| `iets (cold)` | 522.3 ± 17.6 | +13252.6% | (133.5x slower) |
| `nix` | 1305.1 ± 13.4 | +33263.1% | (333.6x slower) |
| `lix` | 1162.2 ± 9.8 | +29609.4% | (297.1x slower) |
| `detsys` | 1937.4 ± 40.3 | +49424.3% | (495.2x slower) |
