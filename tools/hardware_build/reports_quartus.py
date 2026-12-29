"""Quartus synthesis and TimeQuest report parsing."""

import argparse
import re
from datetime import datetime
from decimal import Decimal
from pathlib import Path

from .common import (
    BUILD_ROOT,
    QUARTUS_ERROR_RE,
    BuildError,
    quote_tcl_path,
    rel,
    require_tool,
    run_command,
)
from .manifest import load_manifest
from .report_common import format_duration, print_table, print_unavailable, report_lines

TIMING_PATH_LINE_WIDTH = 88


def short_quartus_node(node: str) -> str:
    """Remove redundant module names from a Quartus hierarchy node."""
    parts: list[str] = []
    for part in node.split("|"):
        module, separator, instance = part.partition(":")
        parts.append(instance if separator else module)
    return "/".join(parts)


def wrap_timing_node(node: str, first_prefix: str, continuation_prefix: str) -> list[str]:
    """Wrap a hierarchy only between levels so endpoint names stay readable."""
    width = TIMING_PATH_LINE_WIDTH - len(first_prefix)
    lines: list[str] = []
    current = ""
    for part in short_quartus_node(node).split("/"):
        candidate = f"{current}/{part}" if current else part
        if current and len(candidate) > width:
            lines.append(current)
            current = part
            width = TIMING_PATH_LINE_WIDTH - len(continuation_prefix)
        else:
            current = candidate
    if current:
        lines.append(current)
    return [f"{first_prefix}{lines[0]}", *[f"{continuation_prefix}{line}" for line in lines[1:]]]


def print_timing_paths(rows: list[list[str]], indices: dict[str, int]) -> None:
    """Print concise timing-path cards without unbounded table columns."""
    print("\nPath summary:")
    print("  #   Slack (ns)  Delay (ns)  Req (ns)  Skew (ns)")
    for number, row in enumerate(rows, start=1):
        print(
            f"  {number:>2}  {row[indices['Slack']]:>10}  "
            f"{row[indices['Data Delay']]:>10}  {row[indices['Relationship']]:>8}  "
            f"{row[indices['Clock Skew']]:>9}"
        )
        print(*wrap_timing_node(row[indices["From Node"]], "      from: ", "            "), sep="\n")
        print(*wrap_timing_node(row[indices["To Node"]], "        to: ", "            "), sep="\n")

def parse_quartus_summary(lines: list[str]) -> list[list[str]]:
    resources: list[list[str]] = []
    wanted = (
        "Logic utilization",
        "Total ALMs",
        "Total combinational functions",
        "Total registers",
        "Total pins",
        "Total block memory bits",
        "Total RAM Blocks",
        "Total memory blocks",
        "Total DSP",
    )
    for raw in lines:
        match = re.match(r"\s*([^:]+?)\s*:\s*(.+?)\s*$", raw)
        if not match or not match.group(1).startswith(wanted):
            continue
        value = match.group(2)
        amount_match = re.match(r"(.+?)\s*/\s*(.+?)\s*\(\s*(\d+)\s*%\s*\)$", value)
        if amount_match:
            resources.append([match.group(1), amount_match.group(1).strip(), amount_match.group(2).strip(), f"{amount_match.group(3)}%"])
        else:
            resources.append([match.group(1), value, "", ""])
    return resources


def quartus_report_table(lines: list[str], title: str) -> tuple[list[str], list[list[str]]]:
    """Return the first semicolon-delimited Quartus table following *title*."""
    for index, raw in enumerate(lines):
        if title not in raw or not raw.strip().startswith(";"):
            continue
        headers: list[str] = []
        rows: list[list[str]] = []
        for table_line in lines[index + 1 :]:
            stripped = table_line.strip()
            if not headers:
                if stripped.startswith(";") and ";" in stripped:
                    headers = [cell.strip() for cell in stripped.strip(";").split(";")]
                continue
            if stripped.startswith("+"):
                if rows:
                    return headers, rows
                continue
            if not stripped.startswith(";"):
                continue
            cells = [cell.strip() for cell in stripped.strip(";").split(";")]
            if len(cells) == len(headers):
                rows.append(cells)
        if headers:
            return headers, rows
    return [], []


def quartus_multicorner_timing(lines: list[str]) -> tuple[dict[str, list[str]], dict[str, list[str]]]:
    """Return per-clock worst slack and TNS rows from Quartus's combined table."""
    headers, rows = quartus_report_table(lines, "Multicorner Timing Analysis Summary")
    if not headers:
        return {}, {}
    name_index = headers.index("Clock")
    slack_rows: dict[str, list[str]] = {}
    tns_rows: dict[str, list[str]] = {}
    current: dict[str, list[str]] | None = None
    for row in rows:
        name = row[name_index]
        if name == "Worst-case Slack":
            current = slack_rows
        elif name == "Design-wide TNS":
            current = tns_rows
        elif current is not None and name:
            current[name] = row
    return slack_rows, tns_rows


def short_quartus_clock_name(name: str) -> str:
    """Convert implementation-specific PLL names into stable report labels."""
    if name == "CLOCK_50":
        return name
    if "PLL_OUTPUT_COUNTER|divclk" in name:
        return "PLL engine clock"
    if "FRACTIONAL_PLL|vcoph" in name:
        return "PLL VCO clock"
    return name


def quartus_timing_summary(lines: list[str]) -> tuple[str, list[list[str]]]:
    """Extract a compact per-clock timing summary from Quartus STA output."""
    clock_headers, clock_rows = quartus_report_table(lines, "Clocks")
    fmax_headers, fmax_rows = quartus_report_table(lines, "Slow 1100mV 85C Model Fmax Summary")
    slack_rows, tns_rows = quartus_multicorner_timing(lines)
    if not (clock_headers and slack_rows):
        return "", []

    def column(headers: list[str], name: str) -> int | None:
        try:
            return headers.index(name)
        except ValueError:
            return None

    clock_name = column(clock_headers, "Clock Name")
    frequency = column(clock_headers, "Frequency")
    setup = 1
    hold = 2
    fmax_name = column(fmax_headers, "Clock Name")
    fmax = column(fmax_headers, "Fmax")
    if None in (clock_name, frequency):
        return "", []

    frequencies = {row[clock_name]: row[frequency] for row in clock_rows}
    fmax_values = (
        {row[fmax_name]: row[fmax] for row in fmax_rows}
        if fmax_name is not None and fmax is not None
        else {}
    )
    timing_rows: list[list[str]] = []
    worst_setup: float | None = None
    worst_tns = "N/A"
    for name, row in slack_rows.items():
        if name not in frequencies:
            continue
        setup_slack = row[setup]
        # Internal PLL VCO clocks only participate in pulse-width analysis.
        # Omit them from this setup/hold-oriented summary.
        if setup_slack == "N/A" and row[hold] == "N/A":
            continue
        try:
            setup_value = float(setup_slack)
            if worst_setup is None or setup_value < worst_setup:
                worst_setup = setup_value
                worst_tns = tns_rows.get(name, ["", "N/A"])[setup]
        except ValueError:
            pass
        timing_rows.append(
            [
                short_quartus_clock_name(name),
                frequencies[name],
                fmax_values.get(name, "N/A"),
                setup_slack,
                tns_rows.get(name, ["", "N/A"])[setup],
                row[hold],
            ]
        )
    if worst_setup is None:
        return "", []
    status = "PASS" if worst_setup >= 0 else "FAIL"
    return f"{status} (worst setup slack {worst_setup:.3f} ns; TNS {worst_tns} ns)", timing_rows


def quartus_table(lines: list[str], title: str) -> tuple[list[str], list[list[str]]]:
    for index, raw in enumerate(lines):
        if title not in raw:
            continue
        for header_index in range(index + 1, min(index + 8, len(lines))):
            header = lines[header_index].strip()
            if not header.startswith(";") or "Compilation Hierarchy Node" not in header:
                continue
            headers = [cell.strip() for cell in header.strip(";").split(";")]
            rows: list[list[str]] = []
            for row_line in lines[header_index + 1 :]:
                stripped = row_line.strip()
                if stripped.startswith("+") and rows:
                    break
                if not stripped.startswith(";") or "|" not in stripped:
                    continue
                cells = stripped.strip(";").split(";")
                cells = [cells[0].rstrip(), *[cell.strip() for cell in cells[1:]]]
                if len(cells) == len(headers):
                    rows.append(cells)
            return headers, rows
    return [], []


def hierarchy_depth(name: str) -> int:
    return (len(name) - len(name.lstrip())) // 3


def quartus_bram_columns(headers: list[str]) -> list[int]:
    """Find hard block-RAM count columns without assuming an FPGA family."""
    indices = []
    for index, header in enumerate(headers):
        normalized = header.strip()
        if re.fullmatch(
            r"M\d+K(?:\s+blocks?|s)?|(?:total\s+)?(?:block\s+)?RAM\s+blocks?|(?:embedded\s+)?memory\s+blocks?",
            normalized,
            re.IGNORECASE,
        ):
            indices.append(index)
    return indices


def quartus_bram_count(row: list[str], indices: list[int]) -> str:
    """Combine hard block-RAM columns when a device exposes multiple sizes."""
    values = [row[index] for index in indices if row[index] not in ("", "N/A", "-")]
    if not values:
        return ""
    try:
        return str(sum(int(value.replace(",", "")) for value in values))
    except ValueError:
        return "/".join(values)


def format_quartus_utilization(value: str) -> str:
    """Show the direct count in parentheses only when it differs from the total."""
    number = r"\d[\d,]*(?:\.\d+)?"
    match = re.fullmatch(rf"({number})(?:\s*\(\s*({number})\s*\))?", value)
    if not match:
        return value

    total, direct = match.groups()
    total_count = Decimal(total.replace(",", ""))
    total_display = total if total_count else "0"
    if direct is None:
        return total_display
    direct_count = Decimal(direct.replace(",", ""))
    if direct_count == total_count:
        return total_display
    return f"{total_display} ({direct if direct_count else '0'})"


def quartus_hierarchy(lines: list[str], fitter: bool, verbose: bool) -> list[list[str]]:
    title = "Fitter Resource Utilization by Entity" if fitter else "Analysis & Synthesis Resource Utilization by Entity"
    headers, raw_rows = quartus_table(lines, title)
    if not headers:
        return []
    indices = {header: index for index, header in enumerate(headers)}
    name_index = indices["Compilation Hierarchy Node"]
    library_index = indices.get("Library Name")
    logic_header = "ALMs needed [=A-B+C]" if fitter else "Combinational ALUTs"
    bram_indices = quartus_bram_columns(headers)
    selected: list[list[str]] = []
    for row in raw_rows:
        name = row[name_index]
        depth = hierarchy_depth(name)
        generated = any(marker in name for marker in ("auto_generated", "altsyncram:", "altera_pll:"))
        if not verbose and (depth > 3 or generated or (library_index is not None and row[library_index] != "work")):
            continue
        display_name = name.lstrip().lstrip("|").rstrip("|")
        selected.append(
            [
                f"{'  ' * depth}{display_name}",
                format_quartus_utilization(row[indices[logic_header]]),
                format_quartus_utilization(row[indices["Dedicated Logic Registers"]]),
                format_quartus_utilization(row[indices["Block Memory Bits"]]),
                quartus_bram_count(row, bram_indices),
                format_quartus_utilization(row[indices["DSP Blocks"]]),
            ]
        )
    return selected


def quartus_synth_report(build_dir: Path, verbose: bool = False) -> bool:
    timing_paths = sorted(build_dir.glob("*.sta.summary")) + sorted(build_dir.glob("*.sta.rpt"))
    fit_paths = sorted(build_dir.glob("*.fit.rpt"))
    map_paths = sorted(build_dir.glob("*.map.rpt"))
    fit_summary_paths = sorted(build_dir.glob("*.fit.summary"))
    map_summary_paths = sorted(build_dir.glob("*.map.summary"))
    summary = report_lines(fit_summary_paths) or report_lines(map_summary_paths)
    timing = report_lines(timing_paths)
    resources = parse_quartus_summary(summary)
    timing_status, timing_rows = quartus_timing_summary(timing)
    fit_lines = report_lines(fit_paths)
    components = quartus_hierarchy(fit_lines, True, verbose)
    if not components:
        components = quartus_hierarchy(report_lines(map_paths), False, verbose)
    found = bool(resources or timing_rows or components)
    if not found:
        return False
    print_table("Device utilization", ["Resource", "Used", "Available", "Use"], resources)
    if timing_rows:
        print(f"\nClock and timing: {timing_status}")
        print("  Fmax is reported for the slow 1100mV 85C corner; slack and TNS are worst-case across corners.")
        print_table("Clock summary", ["Clock", "Target", "Fmax", "Setup WNS", "Setup TNS", "Hold WNS"], timing_rows)
    else:
        print_unavailable("Clock and timing", "timing report not generated")
    print_table("Utilization by component", ["Component", "Logic", "Registers", "Memory bits", "BRAMs", "DSP"], components)
    return True


def quartus_partial_report(build_dir: Path) -> bool:
    log_paths = sorted(build_dir.glob("quartus_*.log"))
    if not log_paths:
        return False
    lines = report_lines(log_paths)
    if not lines:
        return False

    errors = [line.strip() for line in lines if QUARTUS_ERROR_RE.search(line)]
    warnings = sum(1 for line in lines if re.match(r"\s*Warning(?:\s+\(\d+\))?:", line))
    entities = {
        match.group(1)
        for line in lines
        if (match := re.search(r"Found entity \d+:\s+([A-Za-z_][A-Za-z0-9_$]*)", line))
    }
    elaborated = [
        match.group(1)
        for line in lines
        if (match := re.search(r'Elaborating entity "([^"]+)"', line))
    ]
    completed = any("Processing ended:" in line or "successful. 0 errors" in line.lower() for line in lines)
    started_match = next(
        (re.search(r"Processing started:\s+(.+)$", line) for line in lines if "Processing started:" in line),
        None,
    )
    elapsed_text = "unknown"
    if started_match:
        try:
            started = datetime.strptime(started_match.group(1).strip(), "%a %b %d %H:%M:%S %Y").astimezone()
            ended = max(path.stat().st_mtime for path in log_paths)
            elapsed_text = format_duration(max(0.0, ended - started.timestamp()))
        except ValueError:
            pass

    print("\nPartial synthesis progress:")
    print(f"  Analysis & Synthesis: {'complete' if completed else 'incomplete'}")
    print(f"  Approximate logged runtime: {elapsed_text}")
    print(f"  Parsed entities: {len(entities)}")
    print(f"  Elaborated hierarchy entries: {len(elaborated)}")
    print(f"  Warnings: {warnings}")
    if elaborated:
        print(f"  Last elaborated entity: {elaborated[-1]}")
    if errors:
        print("  Quartus errors:")
        for error in errors[-8:]:
            print(f"    {error}")
    elif not completed:
        print("  Termination: cause unknown; the log ends without a Quartus error or completion record")
    print("  Resource utilization and Fmax are unavailable because mapping did not reach report generation.")
    return True

def command_timing_paths(args: argparse.Namespace) -> int:
    """Run TimeQuest and print failing paths, or tightest passing paths when clean."""
    if args.limit < 1:
        raise BuildError("--limit must be at least 1")
    manifest = load_manifest()
    targets = manifest["synthesis_targets"]
    if args.target not in targets:
        raise BuildError(f"Unknown synthesis target '{args.target}'")
    target = targets[args.target]
    if target["tool"] != "quartus":
        raise BuildError("timing-paths currently supports Quartus targets only")
    build_dir = BUILD_ROOT / args.target
    project = build_dir / "fpga_chess.qpf"
    if not project.exists():
        raise BuildError(f"No Quartus project found for target '{args.target}'")

    require_tool("quartus_sta")
    failing_report = build_dir / "failing_setup_paths.rpt"
    tightest_report = build_dir / "tightest_setup_paths.rpt"
    script = build_dir / "report_failing_paths.tcl"
    script.write_text(
        "\n".join(
            [
                "project_open fpga_chess -revision fpga_chess",
                "create_timing_netlist",
                "read_sdc",
                "update_timing_netlist",
                # Keep the reports separate so passing paths are never presented
                # as failures when the design meets all setup requirements.
                f"report_timing -setup -less_than_slack 0.0 -npaths {args.limit} -nworst 1 -detail summary -file {{{quote_tcl_path(failing_report)}}}",
                f"report_timing -setup -npaths {args.limit} -nworst 1 -detail summary -file {{{quote_tcl_path(tightest_report)}}}",
                "delete_timing_netlist",
                "project_close",
                "",
            ]
        ),
        encoding="utf-8",
    )
    log = build_dir / "quartus_timing_paths.log"
    code, output, elapsed = run_command(["quartus_sta", "-t", str(script)], build_dir, log)
    if code != 0 or QUARTUS_ERROR_RE.search(output):
        raise BuildError(f"Quartus timing-path analysis failed; see {rel(log)}")
    if not failing_report.exists() or not tightest_report.exists():
        raise BuildError("Quartus did not produce one or more timing-path reports")
    failing_text = failing_report.read_text(encoding="utf-8", errors="replace").strip()
    headers, rows = quartus_report_table(failing_text.splitlines(), "Report Timing")
    if rows:
        report = failing_report
        heading = f"Worst failing setup paths (up to {args.limit}; {elapsed:.2f}s):"
    else:
        report = tightest_report
        passing_text = tightest_report.read_text(encoding="utf-8", errors="replace").strip()
        headers, rows = quartus_report_table(passing_text.splitlines(), "Report Timing")
        heading = f"Timing met: tightest passing setup paths (up to {args.limit}; {elapsed:.2f}s):"
    print(f"\n{heading}")
    if rows:
        indices = {header: index for index, header in enumerate(headers)}
        print_timing_paths(rows, indices)
    elif report == tightest_report:
        print("  No setup paths were reported.")
    print(f"\n  Report: {rel(report)}")
    return 0
