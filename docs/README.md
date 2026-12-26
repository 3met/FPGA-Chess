# Documentation

- [Run the engine on a DE1-SoC](usage/de1-soc-uci.md) for board setup, programming, and UCI.
- [Explore the RTL](rtl/README.md) for the board, host transport, engine, search controller, and shared pipelines.
- [Build, test, and synthesize](development/build-test-synthesis.md) for source sets, configuration profiles, and verification.

## Design and interfaces

| Topic | Page |
| --- | --- |
| Search algorithm and scoring | [Search design](architecture/search-design.md) |
| RTL types and board representation | [Data model](architecture/data-model.md) |
| Static evaluation and exported models | [Evaluation design](architecture/evaluation-design.md) · [Model format](architecture/evaluation-file.md) |
| Host-to-FPGA byte stream | [Commands and responses](protocols/host-fpga-protocol.md) · [Binary encoding](protocols/binary-encoding.md) |

## Measure and tune

- [Runtime profiling](development/engine-profiling.md)
- [Stockfish benchmarks](development/stockfish-benchmark.md)
- [Search policy tuning](development/search-parameter-tuning.md)
- [Evaluation and NNUE tuning](development/evaluation-tuning.md)
