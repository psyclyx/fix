| Command | Mean Wall Time [ms] | Change | Factor |
|:---|---:|---:|:---|
| `fix (inc)` | 11.1 ± 3.0 |  |  |
| `fix (warm)` | 945.1 ± 67.7 | +8420.9% | (85.2x slower) |
| `fix (no-gc)` | 741.9 ± 24.5 | +6589.2% | (66.9x slower) |
| `fix (cold)` | 1122.2 ± 48.1 | +10017.5% | (101.2x slower) |
| `nix` | 6427.6 ± 49.7 | +57850.2% | (579.5x slower) |
| `lix` | 6502.6 ± 156.4 | +58526.8% | (586.3x slower) |
| `detsys` | 4512.5 ± 42.2 | +40584.2% | (406.8x slower) |
