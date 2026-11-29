| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 4.0 ± 0.3 |  |  |
| `fix (warm)` | 72.8 ± 1.1 | +1738.8% | (18.4x slower) |
| `fix (no-gc)` | 72.2 ± 1.5 | +1722.8% | (18.2x slower) |
| `fix (cold)` | 73.7 ± 1.7 | +1760.0% | (18.6x slower) |
| `iets (inc)` | 3.8 ± 0.2 | -3.9% |  |
| `iets (warm)` | 66.0 ± 2.9 | +1566.4% | (16.7x slower) |
| `iets (cold)` | 65.0 ± 0.4 | +1541.4% | (16.4x slower) |
| `nix` | 152.3 ± 1.6 | +3745.4% | (38.5x slower) |
| `lix` | 135.1 ± 2.2 | +3310.2% | (34.1x slower) |
| `detsys` | 207.5 ± 4.8 | +5138.5% | (52.4x slower) |
