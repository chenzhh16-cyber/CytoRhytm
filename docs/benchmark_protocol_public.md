# Public High-Dimensional Dataset Benchmark Protocol (CytoRhytm vs. direct `umap-learn` vs. FlowJo)

This protocol produces reproducible, manuscript-ready head-to-head benchmarks on public high-dimensional flow cytometry datasets for *Cytometry Part A* / *Bioinformatics* evaluation.

## 1. Recommended Public Datasets

1. **40-Color Full-Spectrum Human PBMC (OMIP-069)** — *Primary high-dimensional showcase*
   - Reference: Park et al., *Cytometry Part A* 97(10):1044–1051 (2020), DOI: `10.1002/cyto.a.24213`.
   - Repository: FlowRepository (`FR-FCM-Z2QV`, unmixed FCS 3.1 files).
   - Recommended subset: 2–4 PBMC donor tubes (≥ 100,000 events total across ~40 fluorescence detectors).
2. **8-Color ICS Reference Dataset (FlowKit Public Data)** — *Cross-tool gating + FlowJo `.wsp` parity*
   - Repository: `https://github.com/whitews/FlowKit/tree/master/data/8_color_data_set` (`101_DEN084Y5_15_E01_008_clean.fcs`, `101_DEN084Y5_15_E03_009_clean.fcs`, and `8_color_ICS.wsp`).

Save downloaded `.fcs` files into a local ignored directory such as `.cytorhytm/public-omip069/`.

## 2. Optional: Prepare an Isolated direct `umap-learn` Baseline Environment

The benchmark compares the app engine against a direct call with the same Adam parameters. Both use the current Python environment unless you supply a second interpreter. To prepare one, run

```sh
python3.11 -m venv .cytorhytm/cpu-umap-env
.cytorhytm/cpu-umap-env/bin/python -m pip install -r requirements-engine.txt
```

## 3. Run the Automated Apple Silicon Benchmark (app engine and official Adam)

```sh
.cytorhytm/bundle-env/bin/python -m examples.benchmark_public_dataset \
  --fcs .cytorhytm/public-omip069 \
  --sizes 10000 50000 100000 250000 \
  --repeats 3 \
  --cpu-python .cytorhytm/cpu-umap-env/bin/python \
  --out .cytorhytm/public-benchmark-omip069
```

Each backend executes in a fresh isolated subprocess on the exact same preprocessed `float32` matrix (Logicle-transformed + z-scored signal channels), recording:
- Wall-clock UMAP fitting time (median of 3 repeats after a separate warm-up process)
- Peak process resident memory (`ru_maxrss`, MiB) and SHA-256 of each float32 embedding
- Exact 15-nearest-neighbor overlap across 1,024 fixed query points

Generated files in `--out`:
- `benchmark_table.md` — Timings and a coordinate equality check across calls and repeats
- `benchmark_table.csv` — Raw table for plotting Figure 3
- `benchmark_summary.json` — Full provenance (chip, unified memory, macOS version, FCS SHA-256)
- `flowjo_comparison_template.md` — Pre-filled worksheet for manual FlowJo comparison

## 4. Matched Manual FlowJo Comparison Protocol (Same Mac)

Because FlowJo is a closed-source GUI application, run the matched comparison manually on the same Mac using `flowjo_comparison_template.md`:

1. Quit heavy background apps and run on AC power. Open **Activity Monitor → Memory** to watch FlowJo's peak memory footprint.
2. Load the exact same `.fcs` files into FlowJo v10.x (note whether FlowJo runs under **Rosetta (Intel)** or **Apple (arm64)** in Activity Monitor).
3. Concatenate or downsample to the exact same event counts (`10,000`, `50,000`, `100,000`, `250,000`) and select the exact same fluorescence channels listed in `flowjo_comparison_template.md`.
4. Launch the **UMAP** plugin with matched parameters:
   - `Nearest Neighbors = 15`
   - `Minimum Distance = 0.1`
   - `Number of Epochs = 200` (if exposed; otherwise record FlowJo's default explicitly)
   - `Euclidean` distance
5. Record wall-clock time from clicking **OK** to UMAP completion across 3 runs (plus Activity Monitor peak memory), and enter the values into `flowjo_comparison_template.md`.
6. Also time a **shared terminal-gate edit** across all loaded tubes in FlowJo vs. CytoRhytm for the interactive gating comparison.
