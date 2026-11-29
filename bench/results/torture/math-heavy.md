| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.7 ± 0.2 |  |  |
| `fix (warm)` | 298.0 ± 4.6 | +7931.1% | (80.3x slower) |
| `fix (no-gc)` | 294.8 ± 1.7 | +7845.2% | (79.5x slower) |
| `fix (cold)` | 296.2 ± 1.2 | +7881.1% | (79.8x slower) |
| `iets (inc)` | 3.6 ± 0.2 | -2.8% |  |
| `iets (warm)` | 516.9 ± 8.6 | +13828.2% | (139.3x slower) |
| `iets (cold)` | 528.9 ± 13.9 | +14152.3% | (142.5x slower) |
| `nix` | 1296.7 ± 8.2 | +34842.6% | (349.4x slower) |
| `lix` | 1152.6 ± 12.2 | +30958.2% | (310.6x slower) |
| `detsys` | 1930.6 ± 13.8 | +51924.4% | (520.2x slower) |
