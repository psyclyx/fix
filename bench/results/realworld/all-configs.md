| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 27.7 ± 36.0 |  |  |
| `fix (warm)` | 977.9 ± 45.4 | +3429.0% | (35.3x slower) |
| `fix (no-gc)` | 741.6 ± 42.8 | +2576.3% | (26.8x slower) |
| `fix (cold)` | 1129.4 ± 56.7 | +3975.4% | (40.8x slower) |
| `nix` | 6414.3 ± 38.8 | +23046.5% | (231.5x slower) |
| `lix` | 6528.9 ± 143.5 | +23460.0% | (235.6x slower) |
| `detsys` | 4539.1 ± 23.3 | +16279.8% | (163.8x slower) |
