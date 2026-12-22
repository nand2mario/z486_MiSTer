#!/usr/bin/env python3
"""Switch z486 MiSTer Quartus build profiles.

The profile controls three things that are otherwise easy to mix up:

* the generated main PLL files under rtl/
* the top-level CLOCK_RATE_HZ localparam
* the timing/optimization assignments in z486_mister.qsf
"""

from __future__ import annotations

import argparse
import filecmp
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path


PROJECT = "z486_mister"
PROJECT_DIR = Path(__file__).resolve().parent
QSF = PROJECT_DIR / "z486_mister.qsf"
TOP = PROJECT_DIR / "z486_mister.sv"
PROFILES_DIR = PROJECT_DIR / "profiles"

PLL_FILES = (
    Path("rtl/pll.qip"),
    Path("rtl/pll.v"),
    Path("rtl/pll/pll_0002.v"),
)

PROFILE_BLOCK_BEGIN = "# BEGIN build_profile.py settings"
PROFILE_BLOCK_END = "# END build_profile.py settings"


@dataclass(frozen=True)
class Profile:
    name: str
    description: str
    pll_summary: str
    clock_rate_hz: int
    enable_hw_debug: bool
    assignments: tuple[tuple[str, str], ...]


PROFILES: dict[str, Profile] = {
    "base": Profile(
        name="base",
        description="50 MHz clk_cpu / 25 MHz clk_soc, 225 deg SDRAM, HW debugger enabled",
        pll_summary="50 / 25 MHz, SDRAM phase 225 deg",
        clock_rate_hz=50_000_000,
        enable_hw_debug=True,
        assignments=(
            ("OPTIMIZATION_MODE", "BALANCED"),
            ("ALLOW_POWER_UP_DONT_CARE", "ON"),
            ("REMOVE_REDUNDANT_LOGIC_CELLS", "ON"),
            ("FITTER_AGGRESSIVE_ROUTABILITY_OPTIMIZATION", "ALWAYS"),
        ),
    ),
    "debug": Profile(
        name="debug",
        description="65 MHz clk_cpu / 32.5 MHz clk_soc, 180 deg SDRAM, HW debugger enabled",
        pll_summary="65 / 32.5 MHz, SDRAM phase 180 deg",
        clock_rate_hz=65_000_000,
        enable_hw_debug=True,
        assignments=(
            ("OPTIMIZATION_MODE", "BALANCED"),
            ("ALLOW_POWER_UP_DONT_CARE", "ON"),
            ("REMOVE_REDUNDANT_LOGIC_CELLS", "ON"),
            ("FITTER_AGGRESSIVE_ROUTABILITY_OPTIMIZATION", "ALWAYS"),
        ),
    ),
    "stable": Profile(
        name="stable",
        description="75 MHz clk_cpu / 37.5 MHz clk_soc, 180 deg SDRAM, STA-closed target, HW debug off",
        pll_summary="75 / 37.5 MHz, SDRAM phase 180 deg",
        clock_rate_hz=75_000_000,
        enable_hw_debug=False,
        assignments=(
            ("OPTIMIZATION_MODE", "BALANCED"),
            ("ALLOW_POWER_UP_DONT_CARE", "ON"),
            ("OPTIMIZE_POWER_DURING_FITTING", "OFF"),
            ("OPTIMIZE_POWER_DURING_SYNTHESIS", "OFF"),
            ("FITTER_EFFORT", '"STANDARD FIT"'),
            ("QII_AUTO_PACKED_REGISTERS", '"MINIMIZE AREA"'),
            ("ALM_REGISTER_PACKING_EFFORT", "HIGH"),
            ("FINAL_PLACEMENT_OPTIMIZATION", "ALWAYS"),
            ("ENABLE_BENEFICIAL_SKEW_OPTIMIZATION", "ON"),
            ("PHYSICAL_SYNTHESIS_COMBO_LOGIC", "OFF"),
            ("PHYSICAL_SYNTHESIS_COMBO_LOGIC_FOR_AREA", "ON"),
            ("PHYSICAL_SYNTHESIS_REGISTER_RETIMING", "OFF"),
            ("PHYSICAL_SYNTHESIS_REGISTER_DUPLICATION", "OFF"),
            ("REMOVE_REDUNDANT_LOGIC_CELLS", "ON"),
            ("ROUTER_TIMING_OPTIMIZATION_LEVEL", "MAXIMUM"),
            ("ROUTER_CLOCKING_TOPOLOGY_ANALYSIS", "ON"),
            ("FITTER_AGGRESSIVE_ROUTABILITY_OPTIMIZATION", "ALWAYS"),
            ("SEED", "7"),
        ),
    ),
    "production": Profile(
        name="production",
        description="90 MHz clk_cpu / 45 MHz clk_soc, 180 deg SDRAM, area-aware high-perf fit, HW debug off",
        pll_summary="90 / 45 MHz, SDRAM phase 180 deg",
        clock_rate_hz=90_000_000,
        enable_hw_debug=False,
        assignments=(
            ("OPTIMIZATION_MODE", '"HIGH PERFORMANCE EFFORT"'),
            ("ALLOW_POWER_UP_DONT_CARE", "ON"),
            ("OPTIMIZE_POWER_DURING_FITTING", "OFF"),
            ("OPTIMIZE_POWER_DURING_SYNTHESIS", "OFF"),
            ("FITTER_EFFORT", '"STANDARD FIT"'),
            ("QII_AUTO_PACKED_REGISTERS", '"MINIMIZE AREA"'),
            ("ALM_REGISTER_PACKING_EFFORT", "HIGH"),
            ("FINAL_PLACEMENT_OPTIMIZATION", "ALWAYS"),
            ("ENABLE_BENEFICIAL_SKEW_OPTIMIZATION", "ON"),
            ("PHYSICAL_SYNTHESIS_COMBO_LOGIC", "ON"),
            ("PHYSICAL_SYNTHESIS_COMBO_LOGIC_FOR_AREA", "ON"),
            ("PHYSICAL_SYNTHESIS_REGISTER_RETIMING", "OFF"),
            ("PHYSICAL_SYNTHESIS_REGISTER_DUPLICATION", "OFF"),
            ("REMOVE_REDUNDANT_LOGIC_CELLS", "ON"),
            ("ROUTER_TIMING_OPTIMIZATION_LEVEL", "MAXIMUM"),
            ("ROUTER_CLOCKING_TOPOLOGY_ANALYSIS", "ON"),
            ("FITTER_AGGRESSIVE_ROUTABILITY_OPTIMIZATION", "ALWAYS"),
            ("SEED", "4"),
        ),
    ),
    "90mhz": Profile(
        name="90mhz",
        description="90 MHz clk_cpu / 45 MHz clk_soc, 180 deg SDRAM, area-aware high-perf fit, HW debug off",
        pll_summary="90 / 45 MHz, SDRAM phase 180 deg",
        clock_rate_hz=90_000_000,
        enable_hw_debug=False,
        assignments=(
            ("OPTIMIZATION_MODE", '"HIGH PERFORMANCE EFFORT"'),
            ("ALLOW_POWER_UP_DONT_CARE", "ON"),
            ("OPTIMIZE_POWER_DURING_FITTING", "OFF"),
            ("OPTIMIZE_POWER_DURING_SYNTHESIS", "OFF"),
            ("FITTER_EFFORT", '"STANDARD FIT"'),
            ("QII_AUTO_PACKED_REGISTERS", '"MINIMIZE AREA"'),
            ("ALM_REGISTER_PACKING_EFFORT", "HIGH"),
            ("FINAL_PLACEMENT_OPTIMIZATION", "ALWAYS"),
            ("ENABLE_BENEFICIAL_SKEW_OPTIMIZATION", "ON"),
            ("PHYSICAL_SYNTHESIS_COMBO_LOGIC", "ON"),
            ("PHYSICAL_SYNTHESIS_COMBO_LOGIC_FOR_AREA", "ON"),
            ("PHYSICAL_SYNTHESIS_REGISTER_RETIMING", "OFF"),
            ("PHYSICAL_SYNTHESIS_REGISTER_DUPLICATION", "OFF"),
            ("REMOVE_REDUNDANT_LOGIC_CELLS", "ON"),
            ("ROUTER_TIMING_OPTIMIZATION_LEVEL", "MAXIMUM"),
            ("ROUTER_CLOCKING_TOPOLOGY_ANALYSIS", "ON"),
            ("FITTER_AGGRESSIVE_ROUTABILITY_OPTIMIZATION", "ALWAYS"),
            ("SEED", "4"),
        ),
    ),
    "95mhz": Profile(
        name="95mhz",
        description="95 MHz clk_cpu / 47.5 MHz clk_soc, 180 deg SDRAM, area-aware high-perf fit, HW debug off",
        pll_summary="95 / 47.5 MHz, SDRAM phase 180 deg",
        clock_rate_hz=95_000_000,
        enable_hw_debug=False,
        assignments=(
            ("OPTIMIZATION_MODE", '"HIGH PERFORMANCE EFFORT"'),
            ("ALLOW_POWER_UP_DONT_CARE", "ON"),
            ("OPTIMIZE_POWER_DURING_FITTING", "OFF"),
            ("OPTIMIZE_POWER_DURING_SYNTHESIS", "OFF"),
            ("FITTER_EFFORT", '"STANDARD FIT"'),
            ("QII_AUTO_PACKED_REGISTERS", '"MINIMIZE AREA"'),
            ("ALM_REGISTER_PACKING_EFFORT", "HIGH"),
            ("FINAL_PLACEMENT_OPTIMIZATION", "ALWAYS"),
            ("ENABLE_BENEFICIAL_SKEW_OPTIMIZATION", "ON"),
            ("PHYSICAL_SYNTHESIS_COMBO_LOGIC", "ON"),
            ("PHYSICAL_SYNTHESIS_COMBO_LOGIC_FOR_AREA", "ON"),
            ("PHYSICAL_SYNTHESIS_REGISTER_RETIMING", "OFF"),
            ("PHYSICAL_SYNTHESIS_REGISTER_DUPLICATION", "OFF"),
            ("REMOVE_REDUNDANT_LOGIC_CELLS", "ON"),
            ("ROUTER_TIMING_OPTIMIZATION_LEVEL", "MAXIMUM"),
            ("ROUTER_CLOCKING_TOPOLOGY_ANALYSIS", "ON"),
            ("FITTER_AGGRESSIVE_ROUTABILITY_OPTIMIZATION", "ALWAYS"),
            ("SEED", "7"),
        ),
    ),
}

CONTROLLED_ASSIGNMENTS = frozenset(
    name for profile in PROFILES.values() for name, _ in profile.assignments
)


def qsf_assignment_line(name: str, value: str) -> str:
    return f"set_global_assignment -name {name} {value}"


def remove_managed_qsf_content(text: str) -> str:
    block_re = re.compile(
        rf"\n?{re.escape(PROFILE_BLOCK_BEGIN)}.*?{re.escape(PROFILE_BLOCK_END)}\n?",
        re.DOTALL,
    )
    text = block_re.sub("\n", text)

    filtered: list[str] = []
    assignment_re = re.compile(r"^\s*set_global_assignment\s+-name\s+([A-Z0-9_]+)\b")
    for line in text.splitlines():
        match = assignment_re.match(line)
        if match and match.group(1) in CONTROLLED_ASSIGNMENTS:
            continue
        filtered.append(line)
    return "\n".join(filtered).rstrip() + "\n"


def insert_profile_qsf_block(text: str, profile: Profile) -> str:
    block = [
        PROFILE_BLOCK_BEGIN,
        f"# Active profile: {profile.name}",
        f"# {profile.description}",
    ]
    block.extend(qsf_assignment_line(name, value) for name, value in profile.assignments)
    block.append(PROFILE_BLOCK_END)
    block_text = "\n".join(block)

    marker = 'set_global_assignment -name TIMEQUEST_MULTICORNER_ANALYSIS OFF'
    if marker in text:
        return text.replace(marker, marker + "\n" + block_text, 1)

    return text.rstrip() + "\n\n" + block_text + "\n"


def apply_qsf_profile(profile: Profile, dry_run: bool) -> None:
    text = QSF.read_text()
    updated = insert_profile_qsf_block(remove_managed_qsf_content(text), profile)
    if dry_run:
        if updated != text:
            print(f"Would update {QSF.relative_to(PROJECT_DIR)}")
        return
    QSF.write_text(updated)


def copy_pll_profile(profile: Profile, dry_run: bool) -> None:
    profile_dir = PROFILES_DIR / profile.name
    missing = [str(profile_dir / path) for path in PLL_FILES if not (profile_dir / path).exists()]
    if missing:
        raise SystemExit("Missing profile PLL files:\n" + "\n".join(missing))

    for rel in PLL_FILES:
        src = profile_dir / rel
        dst = PROJECT_DIR / rel
        if dry_run:
            print(f"Would copy {src.relative_to(PROJECT_DIR)} -> {dst.relative_to(PROJECT_DIR)}")
            continue
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)


def format_clock_rate(value: int) -> str:
    return f"{value:_}"


def apply_top_clock_rate(profile: Profile, dry_run: bool) -> None:
    text = TOP.read_text()
    updated, count = re.subn(
        r"^localparam[ \t]+CLOCK_RATE_HZ[ \t]*=[ \t]*[0-9_]+;[ \t]*$",
        f"localparam CLOCK_RATE_HZ = {format_clock_rate(profile.clock_rate_hz)};",
        text,
        count=1,
        flags=re.MULTILINE,
    )
    if count != 1:
        raise SystemExit(f"Expected exactly one CLOCK_RATE_HZ localparam in {TOP.name}")

    hw_val = "1'b1" if profile.enable_hw_debug else "1'b0"
    updated, hw_count = re.subn(
        r"^(`else\nlocalparam[ \t]+bit[ \t]+ENABLE_HW_DEBUG[ \t]*=[ \t]*)1'b[01];[ \t]*$",
        rf"\g<1>{hw_val};",
        updated,
        count=1,
        flags=re.MULTILINE,
    )
    if hw_count != 1:
        raise SystemExit(f"Expected default ENABLE_HW_DEBUG localparam in {TOP.name}")

    if dry_run:
        if updated != text:
            print(f"Would update {TOP.relative_to(PROJECT_DIR)}")
        return
    TOP.write_text(updated)


def apply_profile(profile: Profile, dry_run: bool) -> None:
    copy_pll_profile(profile, dry_run)
    apply_top_clock_rate(profile, dry_run)
    apply_qsf_profile(profile, dry_run)
    if dry_run:
        return
    print(f"Applied {profile.name}: {profile.pll_summary}")


def profile_mismatches(profile: Profile, project_dir: Path = PROJECT_DIR) -> list[str]:
    """The parts of project_dir that are not the profile's: the qsf settings
    block (marker included), the PLL files, and CLOCK_RATE_HZ."""
    problems = []
    qsf = project_dir / QSF.name
    # The fitter seed is the sweep's variable, not part of the profile: a
    # release qsf records the seed it was picked from.
    text = re.sub(r"^(set_global_assignment -name SEED) \d+$",
                  lambda m: f"{m.group(1)} {dict(profile.assignments).get('SEED', '1')}",
                  qsf.read_text(), flags=re.MULTILINE)
    if insert_profile_qsf_block(remove_managed_qsf_content(text), profile) != text:
        problems.append(f"{qsf.name}: settings block is not the {profile.name} profile's")
    for rel in PLL_FILES:
        if not filecmp.cmp(project_dir / "profiles" / profile.name / rel, project_dir / rel,
                           shallow=False):
            problems.append(f"{rel}: not the {profile.name} PLL ({profile.pll_summary})")
    top_text = (project_dir / TOP.name).read_text()
    match = re.search(r"^localparam[ \t]+CLOCK_RATE_HZ[ \t]*=[ \t]*([0-9_]+);",
                      top_text, re.MULTILINE)
    rate = int(match.group(1).replace("_", "")) if match else None
    if rate != profile.clock_rate_hz:
        problems.append(f"{TOP.name}: CLOCK_RATE_HZ is {rate}, the {profile.name} profile "
                        f"needs {format_clock_rate(profile.clock_rate_hz)}")
    hw_match = re.search(
        r"^`else\nlocalparam[ \t]+bit[ \t]+ENABLE_HW_DEBUG[ \t]*=[ \t]*(1'b[01]);",
        top_text,
        re.MULTILINE,
    )
    want_hw = "1'b1" if profile.enable_hw_debug else "1'b0"
    got_hw = hw_match.group(1) if hw_match else None
    if got_hw != want_hw:
        problems.append(f"{TOP.name}: ENABLE_HW_DEBUG is {got_hw}, the {profile.name} profile "
                        f"needs {want_hw}")
    return problems


def detect_active_profile() -> str | None:
    qsf_text = QSF.read_text()
    match = re.search(r"# Active profile: (\w+)", qsf_text)
    if not match:
        return None
    name = match.group(1)
    return name if name in PROFILES else None


def run_quartus() -> int:
    # Compile from a clean database, as seed_sweep.py does. An in-place compile
    # kept the x87 ROM contents of an old db/ although the .mif files had
    # changed: the board ran FSINCOS as FNOP while the simulators had it.
    for stale in ("db", "incremental_db"):
        shutil.rmtree(PROJECT_DIR / stale, ignore_errors=True)
    return subprocess.call(["quartus_sh", "--flow", "compile", PROJECT], cwd=PROJECT_DIR)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", nargs="?", choices=sorted(PROFILES), help="profile to apply")
    parser.add_argument("--list", action="store_true", help="list available profiles")
    parser.add_argument("--show", action="store_true",
                        help="show the active profile and check the tree matches it (exit 1 if not)")
    parser.add_argument("--dry-run", action="store_true", help="print changes without writing files")
    parser.add_argument("--compile", action="store_true", help="run quartus_sh after applying the profile")
    args = parser.parse_args(argv)

    if args.list:
        for profile in PROFILES.values():
            print(f"{profile.name:10} {profile.description}")
        return 0

    if args.show:
        active = detect_active_profile()
        if active is None:
            print("No active build_profile.py profile marker in z486_mister.qsf")
        else:
            print(f"Active profile marker: {active} ({PROFILES[active].pll_summary})")
            problems = profile_mismatches(PROFILES[active])
            for problem in problems:
                print(f"  MISMATCH {problem}")
            if problems:
                print(f"Run ./build_profile.py {active} to make the tree consistent.")
                return 1
            print("  qsf settings, PLL files and CLOCK_RATE_HZ match")
        return 0

    if args.profile is None:
        parser.error("choose a profile, or use --list/--show")

    profile = PROFILES[args.profile]
    apply_profile(profile, args.dry_run)

    if args.compile and not args.dry_run:
        return run_quartus()

    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
