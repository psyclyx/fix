| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.6 ± 0.4 |  |  |
| `fix (warm)` | 4.4 ± 0.3 | +22.2% |  |
| `fix (no-gc)` | 4.6 ± 0.3 | +30.0% | (1.3x slower) |
| `fix (cold)` | 4.7 ± 0.3 | +31.9% | (1.3x slower) |
| `iets (inc)` | 3.7 ± 0.2 | +4.0% |  |
| `iets (warm)` | 77.2 ± 1.2 | +2066.1% | (21.7x slower) |
| `iets (cold)` | 77.2 ± 1.6 | +2065.0% | (21.7x slower) |
| `nix` | 475.8 ± 20.3 | +13250.2% | (133.5x slower) |
| `lix` | 405.0 ± 10.1 | +11264.8% | (113.6x slower) |
| `detsys` | 611.4 ± 7.8 | +17056.0% | (171.6x slower) |
