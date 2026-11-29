| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.3 |  |  |
| `fix (warm)` | 240.6 ± 3.8 | +6194.5% | (62.9x slower) |
| `fix (no-gc)` | 235.3 ± 3.3 | +6055.1% | (61.6x slower) |
| `fix (cold)` | 236.9 ± 4.1 | +6096.7% | (62.0x slower) |
| `iets (inc)` | 3.8 ± 0.2 | -1.7% |  |
| `iets (warm)` | 333.6 ± 3.6 | +8625.4% | (87.3x slower) |
| `iets (cold)` | 332.5 ± 3.5 | +8598.3% | (87.0x slower) |
| `nix` | 400.4 ± 6.0 | +10372.4% | (104.7x slower) |
| `lix` | 387.8 ± 2.5 | +10043.4% | (101.4x slower) |
| `detsys` | 460.1 ± 3.1 | +11935.5% | (120.4x slower) |
