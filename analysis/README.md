# Analysis notebooks

This directory hosts Jupyter notebooks that consume the JSONL files
produced by `driver/cmd/driver`. Three notebooks are planned:

- `aggregate.ipynb` — group raw measurements into per-system × per-scenario
  percentile tables (P50/P90/P99) for cold and hot runs.
- `hypothesis_testing.ipynb` — apply the H1–H5 statistical tests defined
  in the thesis (Mann-Whitney U for paired latency comparisons,
  Kruskal-Wallis for the multi-factor analysis).
- `tco_model.ipynb` — translate measured throughput and storage
  efficiency into Yandex Cloud monthly cost projections.

Each notebook reads from `../results/*.jsonl` and writes pickled
intermediate artefacts to `./out/` (gitignored).
