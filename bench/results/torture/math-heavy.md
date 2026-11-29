| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.7 ± 0.2 |  |  |
| `fix (warm)` | 286.3 ± 2.3 | +7640.6% | (77.4x slower) |
| `fix (no-gc)` | 284.6 ± 1.3 | +7595.7% | (77.0x slower) |
| `fix (cold)` | 283.8 ± 1.6 | +7572.1% | (76.7x slower) |
| `iets (inc)` | 3.7 ± 0.1 | 0.0% |  |
| `iets (warm)` | 511.0 ± 6.3 | +13716.3% | (138.2x slower) |
| `iets (cold)` | 520.7 ± 15.1 | +13976.7% | (140.8x slower) |
| `nix` | 1294.5 ± 30.5 | +34899.4% | (350.0x slower) |
| `lix` | 1158.6 ± 6.6 | +31226.1% | (313.3x slower) |
| `detsys` | 1943.3 ± 22.6 | +52439.6% | (525.4x slower) |
