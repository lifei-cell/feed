# Fanout threshold benchmark

This benchmark runs two fixed-resource application instances behind Nginx and compares PUSH/PULL under deterministic
friend graphs. Raw data is written to the ignored `results/` directory.

```powershell
# Fast environment/script validation (does not update defaults)
.\loadtest\fanout-threshold\run.ps1 -Profile Smoke

# Full 2-minute warm-up + 5-minute measurement, three repetitions
.\loadtest\fanout-threshold\run.ps1 -Profile Full
```

The full profile covers friend counts `1000, 2000, 5000, 8000, 10000, 15000, 20000, 50000` and read/write ratios
`5:1`, `20:1`, `50:1`. If all confidence gates pass, it updates the application and Compose defaults and copies the
summary to `docs/performance/fanout-threshold-baseline.md`. An inconclusive run exits non-zero and leaves defaults
unchanged.
