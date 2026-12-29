# BambuScan PTX -> MSL -> Metal Compilation Report

- **GPU Device**: `Apple M3 Max` (`maxThreadgroupMemoryLength = 32768` B)
- **Canonical PTX Modules**: 46 (`46` passed)
- **Entry Kernels**: 411 / 411 compiled to live `MTLComputePipelineState`
- **Spilled Static `.shared` (`> 32,768` B -> Unified Memory `[[buffer(4)]]`)**: 5 kernels
- **Total `ptx2msl` Translation Time**: 5865.51 ms
- **Total Cold Metal Compile Time**: 1177892.75 ms
- **Total Warm `MTLBinaryArchive` Reload Time**: 507.48 ms

| DLL | Module | PTX Size | Kernels | Spilled (>32KB) | `ptx2msl` (ms) | Cold Metal (ms) | Warm Cache (ms) | Cache Hit | Status |
|---|---|---:|---:|---:|---:|---:|---:|:---:|:---:|
| `DeepFusion` | `mod_0000_sm89.ptx` | 7791014 B | 35/35 | 0 | 262.72 | 9173.61 | 16.90 | YES | PASS |
| `DeepFusion` | `mod_0001_sm89.ptx` | 6158935 B | 12/12 | 0 | 60.97 | 118.75 | 5.87 | YES | PASS |
| `DeepFusion` | `mod_0002_sm89.ptx` | 10214 B | 4/4 | 0 | 0.50 | 43.32 | 4.99 | YES | PASS |
| `DeepFusion` | `mod_0003_sm89.ptx` | 8717848 B | 9/9 | 0 | 773.98 | 149518.42 | 78.42 | YES | PASS |
| `DeepFusion` | `mod_0004_sm89.ptx` | 14742228 B | 6/6 | 0 | 2274.75 | 755831.86 | 103.88 | YES | PASS |
| `DeepFusion` | `mod_0005_sm89.ptx` | 7554885 B | 3/3 | 0 | 366.25 | 82879.45 | 37.79 | YES | PASS |
| `DeepFusion` | `mod_0006_sm89.ptx` | 2016478 B | 29/29 | 0 | 284.55 | 26040.89 | 19.11 | YES | PASS |
| `DeepFusion` | `mod_0007_sm89.ptx` | 4663346 B | 21/21 | 0 | 1078.34 | 123637.79 | 36.74 | YES | PASS |
| `DeepFusion` | `mod_0008_sm89.ptx` | 8354 B | 4/4 | 0 | 0.37 | 40.23 | 8.78 | YES | PASS |
| `Mesh` | `mod_0000_sm89.ptx` | 114564 B | 2/2 | 0 | 10.40 | 401.95 | 6.53 | YES | PASS |
| `caitlyn` | `mod_0000_sm89.ptx` | 81 B | 0/0 | 0 | 0.06 | 0.00 | 0.00 | N/A | PASS |
| `core_grail` | `mod_0000_sm89.ptx` | 101340 B | 15/15 | 0 | 7.62 | 146.88 | 6.89 | YES | PASS |
| `dragon` | `mod_0000_sm89.ptx` | 443036 B | 21/21 | 4 | 34.64 | 1510.78 | 8.10 | YES | PASS |
| `dragon` | `mod_0001_sm89.ptx` | 4604 B | 1/1 | 0 | 0.56 | 62.00 | 5.86 | YES | PASS |
| `dragon` | `mod_0002_sm89.ptx` | 216400 B | 3/3 | 0 | 21.45 | 1334.49 | 7.21 | YES | PASS |
| `dragon` | `mod_0003_sm89.ptx` | 66215 B | 1/1 | 0 | 7.15 | 395.16 | 6.22 | YES | PASS |
| `embroidery` | `mod_0000_sm89.ptx` | 140998 B | 5/5 | 0 | 12.86 | 603.08 | 6.85 | YES | PASS |
| `gemini` | `mod_0000_sm89.ptx` | 279087 B | 10/10 | 0 | 21.68 | 592.37 | 6.46 | YES | PASS |
| `multiresreconstruction` | `mod_0000_sm89.ptx` | 50446 B | 1/1 | 0 | 4.96 | 340.69 | 5.17 | YES | PASS |
| `multiresreconstruction` | `mod_0001_sm89.ptx` | 853317 B | 27/27 | 0 | 81.28 | 1604.87 | 8.42 | YES | PASS |
| `multiresreconstruction` | `mod_0002_sm89.ptx` | 253073 B | 15/15 | 0 | 20.49 | 574.71 | 6.53 | YES | PASS |
| `multiresreconstruction` | `mod_0003_sm89.ptx` | 1314046 B | 3/3 | 0 | 154.95 | 13330.42 | 12.26 | YES | PASS |
| `recon_forte` | `mod_0000_sm89.ptx` | 325264 B | 18/18 | 0 | 24.24 | 592.37 | 6.73 | YES | PASS |
| `recon_forte` | `mod_0001_sm89.ptx` | 81 B | 0/0 | 0 | 0.06 | 0.00 | 0.00 | N/A | PASS |
| `recon_forte` | `mod_0002_sm89.ptx` | 81 B | 0/0 | 0 | 0.05 | 0.00 | 0.00 | N/A | PASS |
| `recon_forte` | `mod_0003_sm89.ptx` | 81 B | 0/0 | 0 | 0.05 | 0.00 | 0.00 | N/A | PASS |
| `recon_forte` | `mod_0004_sm89.ptx` | 81 B | 0/0 | 0 | 0.05 | 0.00 | 0.00 | N/A | PASS |
| `recon_forte` | `mod_0005_sm89.ptx` | 81 B | 0/0 | 0 | 0.05 | 0.00 | 0.00 | N/A | PASS |
| `recon_forte` | `mod_0006_sm89.ptx` | 9698 B | 4/4 | 0 | 1.00 | 69.68 | 7.43 | YES | PASS |
| `recon_forte` | `mod_0007_sm89.ptx` | 63978 B | 9/9 | 0 | 5.33 | 1371.90 | 6.54 | YES | PASS |
| `recon_forte` | `mod_0008_sm89.ptx` | 11492 B | 3/3 | 0 | 0.75 | 56.28 | 5.53 | YES | PASS |
| `recon_forte` | `mod_0009_sm89.ptx` | 9732 B | 4/4 | 0 | 0.94 | 62.11 | 5.25 | YES | PASS |
| `recon_forte` | `mod_0010_sm89.ptx` | 289242 B | 14/14 | 0 | 32.91 | 1705.67 | 6.27 | YES | PASS |
| `recon_forte` | `mod_0011_sm89.ptx` | 550387 B | 9/9 | 0 | 46.41 | 926.98 | 10.53 | YES | PASS |
| `recon_forte` | `mod_0012_sm89.ptx` | 26360 B | 6/6 | 0 | 1.34 | 57.12 | 5.86 | YES | PASS |
| `recon_forte` | `mod_0013_sm89.ptx` | 2519 B | 1/1 | 0 | 0.22 | 40.71 | 5.15 | YES | PASS |
| `recon_forte` | `mod_0014_sm89.ptx` | 568437 B | 48/48 | 0 | 49.19 | 497.56 | 8.91 | YES | PASS |
| `recon_forte` | `mod_0015_sm89.ptx` | 2663 B | 2/2 | 0 | 0.28 | 52.79 | 6.66 | YES | PASS |
| `recon_forte` | `mod_0016_sm89.ptx` | 37610 B | 4/4 | 0 | 3.53 | 141.54 | 4.86 | YES | PASS |
| `recon_forte` | `mod_0017_sm89.ptx` | 762383 B | 24/24 | 0 | 65.59 | 651.34 | 7.36 | YES | PASS |
| `recon_forte` | `mod_0018_sm89.ptx` | 81 B | 0/0 | 0 | 0.05 | 0.00 | 0.00 | N/A | PASS |
| `recon_forte` | `mod_0019_sm89.ptx` | 81 B | 0/0 | 0 | 0.05 | 0.00 | 0.00 | N/A | PASS |
| `recon_forte` | `mod_0020_sm89.ptx` | 81 B | 0/0 | 0 | 0.05 | 0.00 | 0.00 | N/A | PASS |
| `recon_forte` | `mod_0021_sm89.ptx` | 1282869 B | 22/22 | 1 | 113.55 | 2746.97 | 9.65 | YES | PASS |
| `stitch_glide` | `mod_0000_sm89.ptx` | 30641 B | 6/6 | 0 | 2.48 | 144.08 | 5.30 | YES | PASS |
| `stitch_glide` | `mod_0001_sm89.ptx` | 341532 B | 10/10 | 0 | 36.82 | 593.92 | 6.47 | YES | PASS |
