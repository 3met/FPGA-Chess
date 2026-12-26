"""Load and validate layered engine and search configurations."""

from __future__ import annotations

import hashlib
import json
import math
from pathlib import Path

from software.engine.protocol import MAX_EVAL_SCORE, TIME_MAX_MS
from tools.evaluation_model import load_model, model_digest

from .clocks import resolve_clocks
from .common import BuildError, rel, repo_path

MAX_DIVIDEND = (1 << 32) - 1  # Time-management divider input.


def evaluation_config(config: dict) -> dict:
    """Resolve and validate the explicitly selected model and its content identity."""
    value = config.get("evaluation_file")
    if not isinstance(value, str) or not value:
        raise BuildError("evaluation_file must be a nonempty repository path")
    path = repo_path(value)
    try:
        load_model(path)
        digest = model_digest(path)
    except (OSError, ValueError) as exc:
        raise BuildError(f"Invalid evaluation_file {value}: {exc}") from exc
    return {"evaluation_file": value, "evaluation_digest": digest}


def engine_config_digest(config: dict) -> str:
    """Hash a resolved profile without recursively including an old digest."""
    canonical_value = {key: value for key, value in config.items() if key != "digest"}
    canonical = json.dumps(canonical_value, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(canonical).hexdigest()


def engine_rtl_parameter_values(config: dict) -> dict[str, int | list[int]]:
    """Translate one resolved engine profile into the shared RTL parameters."""
    return {
        "THREAD_COUNT": config["threads"],
        "STACK_DEPTH": config["stack_depth"],
        "NNUE_CACHE_ENTRIES": config["nnue_cache_entries"],
        "TT_TEST_ENTRIES": config.get("tt_test_entries", 0),
        "TT_TAG_BITS": config["tt_tag_bits"],
        "TT_CACHE_INDEX_BITS": config["tt_cache_index_bits"],
        "TT_STORE_FIFO_DEPTH": config["tt_store_fifo_depth"],
        "TT_OUTSTANDING_DEPTH": config["tt_outstanding_depth"],
        "TT_RESPONSE_FIFO_DEPTH": config["tt_response_fifo_depth"],
        "TT_WRITEBACK_FIFO_DEPTH": config["tt_writeback_fifo_depth"],
        "MOVE_MEMORY_ENTRIES": config["move_memory_entries"],
        # Profiles list high priority first. RTL arrays start with bucket zero.
        "MOVE_BUCKET_RATIOS": config["move_bucket_ratios_descending"][::-1],
        "HISTORY_ENTRY_COUNT": config["history_entry_count"],
        "HISTORY_ENTRY_BITS": config["history_entry_bits"],
        "ENABLE_SEARCH_STATS": int(config["search_statistics"]),
    }


def search_rtl_parameter_values(config: dict) -> dict[str, int]:
    """Convert search policy into the constants consumed by the search pipelines."""
    search = config["search"]
    thresholds = search["quiet_bucket_thresholds"]
    increment = search["increment_fraction"]
    hard_time = search["hard_time_fraction"]
    next_depth = search["next_depth_fraction"]
    return {
        "ASPIRATION_STARTING_DELTA": search["aspiration_starting_delta"],
        "ASPIRATION_DELTA_MULTIPLIER_Q3": search["aspiration_delta_multiplier_q3"],
        "LMR_A_Q8": search["lmr_a_q8"],
        "LMR_B_Q8": search["lmr_b_q8"],
        "LMR_MINIMUM_DEPTH": search["lmr_minimum_depth"],
        "LMR_MINIMUM_MOVE_NUMBER": search["lmr_minimum_move_number"],
        "NULL_MINIMUM_DEPTH": search["null_minimum_depth"],
        "NULL_DEEP_DEPTH_THRESHOLD": search["null_deep_depth_threshold"],
        "NULL_SHALLOW_REDUCTION": search["null_shallow_reduction"],
        "NULL_DEEP_REDUCTION": search["null_deep_reduction"],
        "RFP_BASE_MARGIN": search["rfp_base_margin"],
        "RFP_MARGIN_PER_DEPTH": search["rfp_margin_per_depth"],
        "RFP_MAXIMUM_DEPTH": search["rfp_maximum_depth"],
        "FUTILITY_BASE_MARGIN": search["futility_base_margin"],
        "FUTILITY_MARGIN_PER_DEPTH": search["futility_margin_per_depth"],
        "FUTILITY_MAXIMUM_DEPTH": search["futility_maximum_depth"],
        "QDELTA_MARGIN": search["qdelta_margin"],
        "MOVES_TO_GO_BUFFER": search["moves_to_go_buffer"],
        "DEFAULT_MOVES_DIVISOR": search["default_moves_divisor"],
        "INCREMENT_NUMERATOR": increment[0],
        "INCREMENT_DENOMINATOR": increment[1],
        "HARD_BASE_MULTIPLIER": search["hard_base_multiplier"],
        "HARD_TIME_NUMERATOR": hard_time[0],
        "HARD_TIME_DENOMINATOR": hard_time[1],
        "SOFT_FACTOR_DEFAULT": search["soft_factor_default"],
        "SOFT_FACTOR_MINIMUM": search["soft_factor_minimum"],
        "SOFT_FACTOR_MAXIMUM": search["soft_factor_maximum"],
        "STABLE_DEPTH_THRESHOLD": search["stable_depth_threshold"],
        "SCORE_DROP_THRESHOLD": search["score_drop_evalscore"],
        "NEXT_DEPTH_NUMERATOR": next_depth[0],
        "NEXT_DEPTH_DENOMINATOR": next_depth[1],
        "SINGLE_LEGAL_MOVE_MS": search["single_legal_move_ms"],
        "HISTORY_DEFAULT_SCORE": search["history_default_score"],
        "HISTORY_REWARD_PER_DEPTH": search["history_reward_per_depth"],
        "HISTORY_MAXIMUM_REWARD": search["history_maximum_reward"],
        "HISTORY_MALUS_DIVISOR": search["history_malus_divisor"],
        "QUIET_THRESHOLD_1": thresholds[0],
        "QUIET_THRESHOLD_2": thresholds[1],
        "QUIET_THRESHOLD_3": thresholds[2],
        "CASTLING_HISTORY_BONUS": search["castling_history_bonus"],
        "TT_VALIDATE_MINIMUM_DEPTH": search["tt_history_validation_minimum_depth"],
        "TT_VALIDATE_BYPASS_HALFMOVES": search["tt_history_validation_bypass_halfmoves"],
        "TT_STALE_DEPTH_TOLERANCE": search["tt_stale_entry_depth_tolerance"],
    }


def _load_object(path: Path, label: str) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise BuildError(f"Could not load {label} {rel(path)}: {exc}") from exc
    if not isinstance(value, dict):
        raise BuildError(f"{label.capitalize()} {rel(path)} must contain a JSON object")
    return value


def _object(parent: dict, name: str, context: str) -> dict:
    value = parent.get(name)
    if not isinstance(value, dict):
        raise BuildError(f"{context}.{name} must be an object")
    return value


def _require_keys(value: dict, required: set[str], context: str) -> None:
    missing = sorted(required - value.keys())
    extra = sorted(value.keys() - required)
    if missing or extra:
        details = []
        if missing:
            details.append("missing " + ", ".join(missing))
        if extra:
            details.append("unknown " + ", ".join(extra))
        raise BuildError(f"{context} has {'; '.join(details)}")


def _integer(
    parent: dict,
    name: str,
    context: str,
    minimum: int = 0,
    maximum: int | None = None,
) -> int:
    value = parent.get(name)
    if (
        isinstance(value, bool)
        or not isinstance(value, int)
        or value < minimum
        or (maximum is not None and value > maximum)
    ):
        limit = f" between {minimum} and {maximum}" if maximum is not None else f" of at least {minimum}"
        raise BuildError(f"{context}.{name} must be an integer{limit}")
    return value


def _positive_number(parent: dict, name: str, context: str) -> float:
    value = parent.get(name)
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value <= 0:
        raise BuildError(f"{context}.{name} must be a positive finite number")
    return float(value)


def _boolean(parent: dict, name: str, context: str) -> bool:
    value = parent.get(name)
    if not isinstance(value, bool):
        raise BuildError(f"{context}.{name} must be a boolean")
    return value


def _fraction(parent: dict, name: str, context: str) -> list[int]:
    value = parent.get(name)
    if (
        not isinstance(value, list)
        or len(value) != 2
        or any(isinstance(item, bool) or not isinstance(item, int) for item in value)
        or value[0] < 0
        or value[1] <= 0
        or value[0] > value[1]
    ):
        raise BuildError(f"{context}.{name} must be a fraction between zero and one")
    if value[0] * TIME_MAX_MS > MAX_DIVIDEND or value[1] >= 1 << 31:
        raise BuildError(f"{context}.{name} exceeds the time-management arithmetic width")
    return value


def _validate_search(search: dict, path: Path) -> dict:
    context = rel(path)
    _require_keys(
        search,
        {
            "aspiration", "lmr", "null_move", "rfp", "futility", "qsearch_delta_pruning",
            "time_management", "history", "transposition_table",
        },
        context,
    )
    aspiration = _object(search, "aspiration", context)
    lmr = _object(search, "lmr", context)
    null_move = _object(search, "null_move", context)
    rfp = _object(search, "rfp", context)
    futility = _object(search, "futility", context)
    qdelta = _object(search, "qsearch_delta_pruning", context)
    timing = _object(search, "time_management", context)
    history = _object(search, "history", context)
    tt = _object(search, "transposition_table", context)
    _require_keys(aspiration, {"starting_delta", "delta_multiplier"}, f"{context}.aspiration")
    _require_keys(lmr, {"base", "divisor", "minimum_depth", "minimum_move_number"}, f"{context}.lmr")
    _require_keys(
        null_move,
        {"minimum_depth", "deep_depth_threshold", "shallow_reduction", "deep_reduction"},
        f"{context}.null_move",
    )
    _require_keys(
        rfp,
        {"base_margin", "margin_per_depth", "maximum_depth"},
        f"{context}.rfp",
    )
    _require_keys(
        futility,
        {"base_margin", "margin_per_depth", "maximum_depth"},
        f"{context}.futility",
    )
    _require_keys(qdelta, {"margin"}, f"{context}.qsearch_delta_pruning")
    _require_keys(
        timing,
        {
            "moves_to_go_buffer", "default_moves_divisor", "increment_fraction",
            "hard_base_multiplier", "hard_time_fraction", "soft_factor_default",
            "soft_factor_minimum", "soft_factor_maximum", "stable_depth_threshold",
            "score_drop_evalscore", "next_depth_fraction", "single_legal_move_ms",
        },
        f"{context}.time_management",
    )
    _require_keys(
        history,
        {"default_score", "reward_per_depth", "maximum_reward", "malus_divisor", "quiet_bucket_thresholds", "castling_bonus"},
        f"{context}.history",
    )
    _require_keys(
        tt,
        {"history_validation_minimum_depth", "history_validation_bypass_halfmoves", "stale_entry_depth_tolerance"},
        f"{context}.transposition_table",
    )

    thresholds = history.get("quiet_bucket_thresholds")
    if (
        not isinstance(thresholds, list)
        or len(thresholds) != 3
        or any(isinstance(value, bool) or not isinstance(value, int) for value in thresholds)
        or not thresholds[0] < thresholds[1] < thresholds[2]
    ):
        raise BuildError(f"{context}.history.quiet_bucket_thresholds must be three ascending integers")

    base = _positive_number(lmr, "base", f"{context}.lmr")
    divisor = _positive_number(lmr, "divisor", f"{context}.lmr")
    base_q8 = round(base * 256)
    divisor_q8 = round(divisor * 256)
    if base_q8 <= 0 or divisor_q8 <= 0:
        raise BuildError(f"{context}.lmr coefficients are too small for unsigned Q8 representation")

    aspiration_multiplier = _positive_number(
        aspiration, "delta_multiplier", f"{context}.aspiration"
    )
    aspiration_multiplier_q3 = round(aspiration_multiplier * 8)
    if aspiration_multiplier_q3 <= 8:
        raise BuildError(f"{context}.aspiration.delta_multiplier must be greater than one")
    if aspiration_multiplier_q3 > 64:
        raise BuildError(f"{context}.aspiration.delta_multiplier must not exceed eight")

    soft_factor_default = _integer(
        timing, "soft_factor_default", f"{context}.time_management", 1, 15
    )
    soft_factor_minimum = _integer(
        timing, "soft_factor_minimum", f"{context}.time_management", 1, 15
    )
    soft_factor_maximum = _integer(
        timing, "soft_factor_maximum", f"{context}.time_management", 1, 15
    )
    if not soft_factor_minimum <= soft_factor_default <= soft_factor_maximum:
        raise BuildError(
            f"{context}.time_management soft factors must satisfy minimum <= default <= maximum"
        )

    null_minimum_depth = _integer(null_move, "minimum_depth", f"{context}.null_move", 1)
    null_deep_depth_threshold = _integer(null_move, "deep_depth_threshold", f"{context}.null_move", 1)
    null_shallow_reduction = _integer(null_move, "shallow_reduction", f"{context}.null_move", 1)
    null_deep_reduction = _integer(null_move, "deep_reduction", f"{context}.null_move", 1)
    if null_deep_depth_threshold < null_minimum_depth:
        raise BuildError(f"{context}.null_move.deep_depth_threshold must not precede minimum_depth")
    if null_shallow_reduction >= null_minimum_depth or null_deep_reduction >= null_deep_depth_threshold:
        raise BuildError(f"{context}.null_move reductions must be smaller than their depth thresholds")

    policy = {
        "aspiration_starting_delta": _integer(
            aspiration, "starting_delta", f"{context}.aspiration", 1, MAX_EVAL_SCORE
        ),
        "aspiration_delta_multiplier_q3": aspiration_multiplier_q3,
        "lmr_a_q8": base_q8,
        "lmr_b_q8": divisor_q8,
        "lmr_minimum_depth": _integer(lmr, "minimum_depth", f"{context}.lmr", 1),
        "lmr_minimum_move_number": _integer(lmr, "minimum_move_number", f"{context}.lmr", 1),
        "null_minimum_depth": null_minimum_depth,
        "null_deep_depth_threshold": null_deep_depth_threshold,
        "null_shallow_reduction": null_shallow_reduction,
        "null_deep_reduction": null_deep_reduction,
        "rfp_base_margin": _integer(rfp, "base_margin", f"{context}.rfp", 0, MAX_EVAL_SCORE),
        "rfp_margin_per_depth": _integer(rfp, "margin_per_depth", f"{context}.rfp", 0, MAX_EVAL_SCORE),
        "rfp_maximum_depth": _integer(rfp, "maximum_depth", f"{context}.rfp", 1),
        "futility_base_margin": _integer(
            futility, "base_margin", f"{context}.futility", 0, MAX_EVAL_SCORE
        ),
        "futility_margin_per_depth": _integer(
            futility, "margin_per_depth", f"{context}.futility", 0, MAX_EVAL_SCORE
        ),
        "futility_maximum_depth": _integer(
            futility, "maximum_depth", f"{context}.futility", 1
        ),
        "qdelta_margin": _integer(
            qdelta, "margin", f"{context}.qsearch_delta_pruning", 0, MAX_EVAL_SCORE
        ),
        "moves_to_go_buffer": _integer(timing, "moves_to_go_buffer", f"{context}.time_management", 0, 65535),
        "default_moves_divisor": _integer(timing, "default_moves_divisor", f"{context}.time_management", 1, 131071),
        "increment_fraction": _fraction(timing, "increment_fraction", f"{context}.time_management"),
        "hard_base_multiplier": _integer(timing, "hard_base_multiplier", f"{context}.time_management", 1),
        "hard_time_fraction": _fraction(timing, "hard_time_fraction", f"{context}.time_management"),
        "soft_factor_default": soft_factor_default,
        "soft_factor_minimum": soft_factor_minimum,
        "soft_factor_maximum": soft_factor_maximum,
        "stable_depth_threshold": _integer(timing, "stable_depth_threshold", f"{context}.time_management", 1, 255),
        "score_drop_evalscore": _integer(
            timing, "score_drop_evalscore", f"{context}.time_management", 0, 32767
        ),
        "next_depth_fraction": _fraction(timing, "next_depth_fraction", f"{context}.time_management"),
        "single_legal_move_ms": _integer(timing, "single_legal_move_ms", f"{context}.time_management", 0, TIME_MAX_MS),
        "history_default_score": _integer(history, "default_score", f"{context}.history", -(1 << 31), (1 << 31) - 1),
        "history_reward_per_depth": _integer(history, "reward_per_depth", f"{context}.history", 1),
        "history_maximum_reward": _integer(history, "maximum_reward", f"{context}.history", 1),
        "history_malus_divisor": _integer(history, "malus_divisor", f"{context}.history", 1),
        "quiet_bucket_thresholds": thresholds,
        "castling_history_bonus": _integer(history, "castling_bonus", f"{context}.history"),
        "tt_history_validation_minimum_depth": _integer(tt, "history_validation_minimum_depth", f"{context}.transposition_table"),
        "tt_history_validation_bypass_halfmoves": _integer(tt, "history_validation_bypass_halfmoves", f"{context}.transposition_table"),
        "tt_stale_entry_depth_tolerance": _integer(tt, "stale_entry_depth_tolerance", f"{context}.transposition_table"),
    }
    # Both clock share and increment can reach their maximum in the same command.
    divisor = min(policy["default_moves_divisor"], 1 + policy["moves_to_go_buffer"])
    numerator, denominator = policy["increment_fraction"]
    max_base = TIME_MAX_MS // divisor + TIME_MAX_MS * numerator // denominator
    if max_base * policy["hard_base_multiplier"] > MAX_DIVIDEND:
        raise BuildError(f"{context}.time_management.hard_base_multiplier can overflow the budget")
    return policy


def validate_search_capacity(config: dict) -> None:
    """Check hardware limits shared by profile files and simulator overrides."""
    threads = _integer(config, "threads", "engine", 1, 255)
    depth = _integer(config, "stack_depth", "engine", 1, 255)
    # Debug addresses 16 through 175 hold ten counters per thread.
    if config["search_statistics"] and threads > 16:
        raise BuildError("Search statistics support at most 16 threads")
    search = config["search"]
    if search["aspiration_starting_delta"] + min(threads - 1, 7) > MAX_EVAL_SCORE:
        raise BuildError("Aspiration starting_delta plus the thread offset must fit EvalScore")
    if search["rfp_maximum_depth"] > depth:
        raise BuildError("RFP maximum depth must not exceed the engine stack depth")
    if search["futility_maximum_depth"] >= depth:
        raise BuildError("Futility maximum predicted depth must be smaller than the engine stack depth")


def load_engine_config(value: str, *, include_evaluation: bool = True,
                       controller: dict | None = None) -> dict:
    """Resolve an engine profile, skipping model I/O for isolated RTL without evaluation."""
    if not isinstance(value, str) or not value:
        raise BuildError("engine_config must be a nonempty repository path")
    engine_path = repo_path(value)
    engine_profile = _load_object(engine_path, "engine configuration")
    _require_keys(
        engine_profile,
        {"evaluation_file", "search_config", "engine", "transposition_table", "history_heuristic", "move_memory", "instrumentation"},
        rel(engine_path),
    )
    search_value = engine_profile.get("search_config")
    if not isinstance(search_value, str) or not search_value:
        raise BuildError(f"Engine configuration {rel(engine_path)}.search_config must be a repository path")
    search_path = repo_path(search_value)
    search_profile = _load_object(search_path, "search configuration")
    engine = _object(engine_profile, "engine", rel(engine_path))
    tt = _object(engine_profile, "transposition_table", rel(engine_path))
    history = _object(engine_profile, "history_heuristic", rel(engine_path))
    move_memory = _object(engine_profile, "move_memory", rel(engine_path))
    instrumentation = _object(engine_profile, "instrumentation", rel(engine_path))
    # Apply bench settings before validating the profile and sizing shared RTL types.
    if controller is not None:
        context = "controller simulation"
        required = {"threads", "stack_depth", "search_statistics", "history_default_score", "tt_test_entries"}
        if "quiet_bucket_thresholds" in controller:
            required.add("quiet_bucket_thresholds")
        _require_keys(controller, required, context)
        engine.update(threads=controller["threads"], stack_depth=controller["stack_depth"])
        instrumentation["search_statistics"] = controller["search_statistics"]
        ordering = _object(search_profile, "history", context)
        ordering["default_score"] = controller["history_default_score"]
        if "quiet_bucket_thresholds" in controller:
            ordering["quiet_bucket_thresholds"] = controller["quiet_bucket_thresholds"]
        if _integer(controller, "tt_test_entries", context, 2) % 2:
            raise BuildError("Controller simulation TT needs complete entry pairs")
    search = _validate_search(search_profile, search_path)
    _require_keys(engine, {"threads", "stack_depth", "nnue_cache_entries"}, f"{rel(engine_path)}.engine")
    _require_keys(tt, {"tag_bits", "cache_index_bits", "store_fifo_depth", "outstanding_depth", "response_fifo_depth", "writeback_fifo_depth"}, f"{rel(engine_path)}.transposition_table")
    _require_keys(history, {"entry_count", "entry_bits"}, f"{rel(engine_path)}.history_heuristic")
    _require_keys(instrumentation, {"search_statistics"}, f"{rel(engine_path)}.instrumentation")
    _require_keys(move_memory, {"entries_per_thread", "bucket_ratios_descending"}, f"{rel(engine_path)}.move_memory")
    entries = _integer(move_memory, "entries_per_thread", f"{rel(engine_path)}.move_memory", 2)
    ratios = move_memory.get("bucket_ratios_descending")
    if (not isinstance(ratios, list) or len(ratios) != 8
            or any(type(ratio) is not int or ratio <= 0 for ratio in ratios)):
        raise BuildError("move_memory.bucket_ratios_descending must contain eight positive integers")
    bucket_unit, remainder = divmod(entries, sum(ratios))
    if remainder:
        raise BuildError("move_memory.entries_per_thread must be a multiple of the bucket ratio sum")
    if any(bucket_unit * ratio >= 2048 for ratio in ratios):
        raise BuildError("move_memory bucket capacities must fit the 11-bit bucket pointers")

    resolved = {
        **(evaluation_config(engine_profile) if include_evaluation else {}),
        "move_memory_entries": entries,
        "move_bucket_ratios_descending": ratios,
        "engine_config": rel(engine_path),
        "search_config": rel(search_path),
        "threads": _integer(engine, "threads", f"{rel(engine_path)}.engine", 1),
        "stack_depth": _integer(engine, "stack_depth", f"{rel(engine_path)}.engine", 1),
        "nnue_cache_entries": _integer(engine, "nnue_cache_entries", f"{rel(engine_path)}.engine", 2),
        "tt_tag_bits": _integer(tt, "tag_bits", f"{rel(engine_path)}.transposition_table", 1, 63),
        "tt_cache_index_bits": _integer(tt, "cache_index_bits", f"{rel(engine_path)}.transposition_table", 1),
        "tt_store_fifo_depth": _integer(tt, "store_fifo_depth", f"{rel(engine_path)}.transposition_table", 2),
        "tt_outstanding_depth": _integer(tt, "outstanding_depth", f"{rel(engine_path)}.transposition_table", 2),
        "tt_response_fifo_depth": _integer(tt, "response_fifo_depth", f"{rel(engine_path)}.transposition_table", 2),
        "tt_writeback_fifo_depth": _integer(tt, "writeback_fifo_depth", f"{rel(engine_path)}.transposition_table", 2),
        "history_entry_count": _integer(history, "entry_count", f"{rel(engine_path)}.history_heuristic", 2),
        "history_entry_bits": _integer(history, "entry_bits", f"{rel(engine_path)}.history_heuristic", 2, 29),
        "search_statistics": _boolean(instrumentation, "search_statistics", f"{rel(engine_path)}.instrumentation"),
        "search": search,
    }
    if resolved["nnue_cache_entries"] & (resolved["nnue_cache_entries"] - 1):
        raise BuildError("engine.nnue_cache_entries must be a power of two")
    # CDC queues use Gray pointers; matching metadata shares the read depth.
    for key in ("tt_outstanding_depth", "tt_response_fifo_depth", "tt_writeback_fifo_depth"):
        depth = resolved[key]
        if depth & (depth - 1):
            raise BuildError(f"{rel(engine_path)}.{key} must be a power of two")
    validate_search_capacity(resolved)
    if resolved["history_entry_count"] & (resolved["history_entry_count"] - 1):
        raise BuildError(f"{rel(engine_path)}.history_heuristic.entry_count must be a power of two")
    history_limit = 1 << (resolved["history_entry_bits"] - 1)
    history_maximum = history_limit - 1
    if not -history_limit <= search["history_default_score"] <= history_maximum:
        raise BuildError(
            f"{rel(search_path)}.history.default_score must fit the configured signed history entry width"
        )
    if search["history_maximum_reward"] > history_maximum:
        raise BuildError(
            f"{rel(search_path)}.history.maximum_reward must fit the configured signed history entry width"
        )
    if search["castling_history_bonus"] >= (1 << resolved["history_entry_bits"]):
        raise BuildError(
            f"{rel(search_path)}.history.castling_bonus must fit the configured signed history entry width"
        )
    if any(not -(1 << 31) <= value < (1 << 31) for value in search["quiet_bucket_thresholds"]):
        raise BuildError(
            f"{rel(search_path)}.history.quiet_bucket_thresholds must fit the signed ordering score"
        )
    if controller is not None:
        resolved["tt_test_entries"] = controller["tt_test_entries"]
    resolved["digest"] = engine_config_digest(resolved)
    return resolved


def load_board_config(value: str, engine_override: str | None = None) -> dict:
    """Bind an engine to the board clocks, honoring an explicit engine selection."""
    if not isinstance(value, str) or not value:
        raise BuildError("board_config must be a nonempty repository path")
    board_path = repo_path(value)
    board = _load_object(board_path, "board configuration")
    _require_keys(board, {"engine_config", "clocks"}, rel(board_path))
    resolved = load_engine_config(board["engine_config"] if engine_override is None else engine_override)
    resolved["board_config"] = rel(board_path)
    resolved["clocks"] = resolve_clocks(board["clocks"])
    resolved["digest"] = engine_config_digest(resolved)
    return resolved


def config_for_target(target: dict) -> dict:
    """Resolve an FPGA board or an isolated module synthesis target."""
    if "board_config" in target:
        return load_board_config(target["board_config"], target.get("engine_config"))
    return load_engine_config(target.get("engine_config"))
