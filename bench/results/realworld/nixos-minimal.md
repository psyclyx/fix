| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 7.9 ± 0.4 |  |  |
| `fix (warm)` | 637.3 ± 217.2 | +8018.2% | (81.2x slower) |
| `fix (no-gc)` | 483.3 ± 24.8 | +6056.5% | (61.6x slower) |
| `fix (cold)` | 632.8 ± 18.2 | +7960.6% | (80.6x slower) |
| `iets (inc)` | 18.1 ± 1.5 | +130.2% | (2.3x slower) |
| `iets (warm)` | 300.5 ± 6.0 | +3728.3% | (38.3x slower) |
| `iets (cold)` | 659.2 ± 11.3 | +8297.5% | (84.0x slower) |
| `nix` | 2021.3 ± 48.3 | +25647.8% | (257.5x slower) |
| `lix` | 1958.8 ± 22.5 | +24851.8% | (249.5x slower) |
| `detsys` | 1628.4 ± 12.8 | +20643.0% | (207.4x slower) |
