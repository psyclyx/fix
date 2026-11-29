| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 8.1 ± 0.4 |  |  |
| `fix (warm)` | 940.1 ± 44.5 | +11574.2% | (116.7x slower) |
| `fix (no-gc)` | 940.0 ± 65.5 | +11573.3% | (116.7x slower) |
| `fix (cold)` | 1084.4 ± 74.2 | +13365.7% | (134.7x slower) |
| `iets (inc)` | 20.6 ± 1.1 | +155.5% | (2.6x slower) |
| `iets (warm)` | 492.4 ± 47.8 | +6014.6% | (61.1x slower) |
| `iets (cold)` | 923.6 ± 15.5 | +11369.6% | (114.7x slower) |
| `nix` | 3077.5 ± 52.6 | +38115.9% | (382.2x slower) |
| `lix` | 2954.6 ± 20.4 | +36589.6% | (366.9x slower) |
| `detsys` | 2262.8 ± 55.7 | +27999.0% | (281.0x slower) |
