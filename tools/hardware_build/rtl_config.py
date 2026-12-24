"""Generate shared RTL type capacities from an explicitly selected configuration."""

import json
from pathlib import Path

from tools.evaluation_model import load_model, model_digest, rtl_parameters, write_roms

from .common import BuildError, repo_path
from .engine_config import _integer, _require_keys, engine_config_for_target, evaluation_config


def load_type_config(path: str) -> dict:
    """Load capacities for standalone module compilation and verification."""
    if not isinstance(path, str) or not path:
        raise BuildError("RTL type_config must be a nonempty path")
    try:
        config = json.loads(repo_path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise BuildError(f"Could not load RTL type configuration {path}: {exc}") from exc
    if not isinstance(config, dict):
        raise BuildError(f"RTL type configuration {path} must contain a JSON object")
    _require_keys(config, {"threads", "stack_depth", "nnue_cache_entries", "evaluation_file"}, path)
    return {**_capacities(config, path), **evaluation_config(config)}


def _capacities(config: dict, context: str) -> dict:
    """Validate shared type widths for standalone and resolved engine profiles."""
    entries = _integer(config, "nnue_cache_entries", context, 2)
    if entries & (entries - 1):
        raise BuildError("nnue_cache_entries must be a power of two")
    return {
        "threads": _integer(config, "threads", context, 1),
        "stack_depth": _integer(config, "stack_depth", context, 1),
        "nnue_cache_entries": entries,
    }


def type_config_for_target(target: dict) -> dict:
    """Use an engine profile when present; otherwise require explicit type capacities."""
    if "engine_config" in target and "type_config" in target:
        raise BuildError("Select either engine_config or type_config, not both")
    config = engine_config_for_target(target)
    if config is not None:
        return config
    if "type_config" not in target:
        raise BuildError("RTL compilation requires an engine_config or type_config")
    return load_type_config(target["type_config"])


def rtl_config_source(config: dict, directory: Path | None = None) -> str:
    """Render RTL types and, for a local build, write ROMs from the same weights."""
    capacities = _capacities(config, "RTL configuration")
    model_path = repo_path(config["evaluation_file"])
    model = load_model(model_path)
    if directory is not None:
        write_roms(directory, model)
    return (
        "// Generated from the selected configuration; do not edit.\n"
        "package rtl_config;\n"
        f"    localparam int THREAD_CAPACITY = {capacities['threads']};\n"
        f"    localparam int SEARCH_STACK_CAPACITY = {capacities['stack_depth']};\n"
        f"    localparam int NNUE_CACHE_ENTRIES = {capacities['nnue_cache_entries']};\n"
        + f"    // Evaluation content: {model_digest(model_path)}\n"
        + rtl_parameters(model, directory)
        + "endpackage : rtl_config\n"
    )


def write_rtl_config(build_dir: Path, config: dict) -> Path:
    """Write each build's package locally so concurrent configurations remain isolated."""
    build_dir.mkdir(parents=True, exist_ok=True)
    path = build_dir / "rtl_config.sv"
    source = rtl_config_source(config, build_dir)
    if not path.exists() or path.read_text(encoding="utf-8") != source:
        path.write_text(source, encoding="utf-8")
    return path
