| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 3.8 ± 0.1 |  |  |
| `fix (warm)` | 5.5 ± 1.5 | +41.8% | (1.4x slower) |
| `fix (cold)` | 4.9 ± 0.2 | +27.0% |  |
| `iets (inc)` | 3.7 ± 0.1 | -3.5% |  |
| `iets (warm)` | 77.1 ± 1.5 | +1903.3% | (20.0x slower) |
| `iets (cold)` | 77.0 ± 1.0 | +1900.9% | (20.0x slower) |
| `nix` | 466.8 ± 7.3 | +12035.7% | (121.4x slower) |
| `lix` | 394.4 ± 3.5 | +10152.7% | (102.5x slower) |
| `detsys` | 616.1 ± 5.7 | +15916.7% | (160.2x slower) |
