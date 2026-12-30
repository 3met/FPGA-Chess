# Shared pipelines

Each directory in [engine/pipelines](../../../../hardware/rtl/engine/pipelines/) has one entry file named `<directory>_pipeline.sv`. The module and its instance in `search.sv` use the same name. Supporting modules sit beside the entry point, and standalone benches follow the grouping in [hardware/tb/pipelines](../../../../hardware/tb/pipelines/).

| Pipeline | Entry module | Responsibility |
| --- | --- | --- |
| [Board](board.md) | [board_pipeline.sv](../../../../hardware/rtl/engine/pipelines/board/board_pipeline.sv) | Applies or reverses board changes and computes child or return policy alongside them. |
| [Move generation](move-generation.md) | [move_generation_pipeline.sv](../../../../hardware/rtl/engine/pipelines/move_generation/move_generation_pipeline.sv) | Generates and orders pseudo-legal candidates. |
| [Move validation](move-generation.md#ordering-move-validation) | [move_validation_pipeline.sv](../../../../hardware/rtl/engine/pipelines/move_validation/move_validation_pipeline.sv) | Checks the pseudo-legality of a supplied ordering move. |
| [NNUE](nnue.md) | [nnue_pipeline.sv](../../../../hardware/rtl/engine/pipelines/nnue/nnue_pipeline.sv) | Sequences accumulator updates and routes scores from the shared evaluator. |
| Node policy | [node_policy_pipeline.sv](../../../../hardware/rtl/engine/pipelines/node_policy/node_policy_pipeline.sv) | Computes node-entry policy from TT, evaluation, and search state. |
| [Repetition](repetition.md) | [repetition_pipeline.sv](../../../../hardware/rtl/engine/pipelines/repetition/repetition_pipeline.sv) | Checks the active-game history and the thread's reversible line. |
| [Transposition table](tt.md) | [tt_pipeline.sv](../../../../hardware/rtl/engine/pipelines/tt/tt_pipeline.sv) | Accepts both lookup and store requests and owns the cache and external-memory path. |

Search tracks which thread owns each outstanding operation. Different pipelines can serve different threads on the same cycle. For arbitration, bypassing, and cancellation, see the [search controller](../search/README.md).
