"""Render build-local SystemVerilog packages from a resolved configuration."""

import re
from pathlib import Path

from tools.evaluation_model import ROM_FILES, load_model, rom_parameter, rtl_parameters, write_roms

from .clocks import clock_rtl_parameters
from .common import BuildError, repo_path, rtl_source_texts
from .engine_config import engine_rtl_parameter_values, load_engine_config, search_rtl_parameter_values

PACKAGES = ("engine_config", "search_config", "evaluation_config", "board_config")


def configuration_inputs(sources: list[Path]) -> dict[str, set[str]]:
    """Collect direct package references and imports, including those in RTL headers."""
    inputs = {}
    for code in rtl_source_texts(sources).values():
        for package, name in re.findall(r"\b(\w+_config)\s*::\s*(\w+|\*)", code):
            if package in PACKAGES:
                inputs.setdefault(package, set()).add(name)
    return inputs


def _constants(values: dict[str, int | list[int]]) -> str:
    """Emit integer arrays, unsigned fixed-point operands and scalar settings."""
    lines = []
    for name, value in values.items():
        if isinstance(value, list):
            items = ", ".join(map(str, value))
            lines.append(f"    localparam int {name}[{len(value)}] = '{{{items}}};\n")
            continue
        kind = "int"
        if name in {"LMR_A_Q8", "LMR_B_Q8", "ASPIRATION_DELTA_MULTIPLIER_Q3"}:
            kind = "int unsigned"
        elif name == "ENABLE_SEARCH_STATS":
            kind = "bit"
        lines.append(f"    localparam {kind} {name} = {value};\n")
    return "".join(lines)


def render_packages(config: dict, inputs: dict[str, set[str]], directory: Path | None = None,
                    build_id: int = 0) -> dict[str, str]:
    """Render portable cache inputs or materialize the selected model ROMs for compilation."""
    packages = {}
    for package in PACKAGES:
        if package not in inputs:
            continue
        if package == "engine_config":
            body = _constants(engine_rtl_parameter_values(config))
        elif package == "search_config":
            body = _constants(search_rtl_parameter_values(config))
        elif package == "board_config":
            if "clocks" not in config:
                raise BuildError("RTL using board_config requires a board profile with operating clocks")
            body = f"    localparam logic [63:0] FPGA_BUILD_ID = 64'h{build_id:016x};\n"
            body += _constants(clock_rtl_parameters(config["clocks"]))
        else:
            fields = inputs[package]
            roms = [name for name in ROM_FILES if "*" in fields or rom_parameter(name) in fields]
            model = load_model(repo_path(config["evaluation_file"]))
            rom_dir = directory / "rom" if directory else None
            if rom_dir and roms:
                write_roms(rom_dir, model, roms)
            body = f"    // Evaluation content: {config['evaluation_digest']}\n"
            body += rtl_parameters(model, rom_dir, roms)
        packages[package] = (
            "// Generated from the selected configuration. Do not edit.\n"
            f"package {package};\n{body}endpackage : {package}\n"
        )
    return packages


def configured_sources(directory: Path, sources: list[Path], config: dict | str,
                       build_id: int = 0) -> list[Path]:
    """Prepend only required packages. Independent RTL needs no profile or ROMs."""
    inputs = configuration_inputs(sources)
    if not inputs:
        return sources
    if isinstance(config, str):
        config = load_engine_config(config, include_evaluation="evaluation_config" in inputs)
    directory.mkdir(parents=True, exist_ok=True)
    paths = []
    for package, source in render_packages(config, inputs, directory, build_id).items():
        path = directory / f"{package}.sv"
        if not path.exists() or path.read_text(encoding="utf-8") != source:
            path.write_text(source, encoding="utf-8")
        paths.append(path)
    return paths + sources
