#!/usr/bin/env python3
"""Correctness scans using real product compilation commands.

full/all includes all available Wine PE variants. core deliberately limits Wine
analysis to native code and the arm64 server; all other component databases are
included. LLVM/compiler builders, downloaded dependencies, and script-only test
programs without compilation databases are outside these product scopes.
"""

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from clang_tidy_db import normalize_entry

REPO = Path(__file__).resolve().parents[1]
LANGUAGES = {".c", ".cc", ".cpp", ".cxx", ".c++", ".m", ".mm"}
COMPONENTS = ("runtime", "wine", "mullion", "dxvk", "mesa")
DIAGNOSTIC = re.compile(r"^(.+?):(\d+):(\d+): (warning|error): (.*?) \[([^\]]+)\]$", re.MULTILINE)


def utc_now():
    return datetime.now(timezone.utc).isoformat()


def write_json(path, value):
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=2) + "\n")
    temporary.replace(path)


def choose_tool(explicit):
    candidates = [explicit] if explicit else [
        str(REPO / "vendor/llvm23/bin/clang-tidy"),
        "/opt/homebrew/opt/llvm/bin/clang-tidy",
        "/usr/local/opt/llvm/bin/clang-tidy",
        shutil.which("clang-tidy"),
    ]
    rejected = []
    for candidate in dict.fromkeys(path for path in candidates if path):
        if not Path(candidate).is_file():
            rejected.append(f"{candidate}: missing")
            continue
        version = subprocess.run([candidate, "--version"], capture_output=True, text=True, timeout=30)
        major = re.search(r"LLVM version\s+(\d+)", version.stdout)
        if not major or int(major.group(1)) != 23:
            rejected.append(f"{candidate}: requires LLVM 23 to match the product compiler")
            continue
        checks = subprocess.run([candidate, "--config={}", "--list-checks",
                                 "--checks=-*,clang-analyzer-core.NullDereference,bugprone-sizeof-expression"],
                                capture_output=True, text=True, timeout=30)
        required = ("clang-analyzer-core.NullDereference", "bugprone-sizeof-expression")
        if checks.returncode or not all(check in checks.stdout for check in required):
            rejected.append(f"{candidate}: required analyzer/bugprone checks unavailable")
            continue
        return candidate, version.stdout.strip(), rejected
    raise RuntimeError("No clang-tidy with both Static Analyzer and bugprone support:\n" + "\n".join(rejected))


def command_arguments(entry):
    return entry.get("arguments") or shlex.split(entry["command"])


def source_path(entry):
    return Path(entry["directory"], entry["file"]).resolve()


def ninja_entries(build_dir):
    targets = ["flagon-media", "flagon-wmqueue", "x87-jit"]
    cache = (build_dir / "CMakeCache.txt").read_text()
    if "FLAGON_BUILD_TESTS:BOOL=ON" in cache:
        targets += ["flagon-media-tests", "flagon-http-tests"]
    command = ["ninja", "-C", str(build_dir), "-t", "commands"] + targets
    result = subprocess.run(command, capture_output=True, text=True, check=True)
    entries = []
    for line in result.stdout.splitlines():
        words = shlex.split(line)
        directory = build_dir
        segments, segment = [], []
        for word in words + ["&&"]:
            if word == "&&":
                segments.append(segment)
                segment = []
            else:
                segment.append(word)
        for words in segments:
            if not words:
                continue
            if words[0] == "cd" and len(words) == 2:
                directory = Path(words[1]).resolve()
                continue
            if not any("clang" in Path(word).name for word in words[:2]):
                continue
            sources = [word for word in words if not word.startswith("-")
                       and Path(word).suffix.lower() in LANGUAGES
                       and Path(directory, word).is_file()]
            for source in sources:
                entries.append({"directory": str(directory), "file": source, "arguments": words})
    return entries


def load_entries(component, build_dir):
    databases, entries = [], []

    def load(path):
        if not path.is_file():
            raise RuntimeError(f"Missing compilation database: {path}; build this component first")
        data = json.loads(path.read_text())
        databases.append({"path": str(path), "entries": len(data)})
        entries.extend((entry, str(path)) for entry in data)

    if component == "runtime":
        builds = [build_dir]
        tests = REPO / "build/cmake-test"
        if tests != build_dir and (tests / "compile_commands.json").is_file():
            builds.append(tests)
        for directory in builds:
            load(directory / "compile_commands.json")
            custom = ninja_entries(directory)
            databases.append({"path": f"{directory}:ninja -t commands", "entries": len(custom)})
            entries.extend((entry, f"{directory}:ninja") for entry in custom)
    elif component == "wine":
        load(REPO / "vendor/proton-wine/build/compile_commands.json")
        load(REPO / "vendor/proton-wine/build/server-arm64/compile_commands.json")
    elif component == "mullion":
        load(REPO / "vendor/mullion-build-x86_64/compile_commands.json")
    elif component == "dxvk":
        for arch in ("w32", "w64"):
            load(REPO / f"vendor/dxvk/build.{arch}/compile_commands.json")
    elif component == "mesa":
        load(REPO / "vendor/mesa/build-x86_64/compile_commands.json")
    return entries, databases


def clean_entry(entry):
    return {key: entry[key] for key in ("directory", "file", "arguments", "output") if key in entry}


def scan_component(component, args, tool, version, rejected):
    directory = args.output_dir / component
    directory.mkdir(parents=True, exist_ok=True)
    summary_path = directory / "summary.json"
    summary = {"format": 2, "component": component, "started": utc_now(), "scope": "full" if args.include_wine_pe else "core",
               "tool": tool, "tool_version": version, "rejected_tools": rejected,
               "configuration": str(REPO / ".clang-tidy"), "configuration_sha256": hashlib.sha256((REPO / ".clang-tidy").read_bytes()).hexdigest(), "jobs": args.jobs,
               "excluded": {}, "results": []}
    try:
        raw, databases = load_entries(component, args.build_dir)
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        summary.update(finished=utc_now(), infrastructure_error=str(error))
        write_json(summary_path, summary)
        print(f"ERROR {component}: {error}", flush=True)
        return 1
    summary["databases"] = databases
    summary["database_entries"] = len(raw)
    summary["outside_product_scope"] = [
        "LLVM/compiler build tools and downloaded third-party dependency sources",
        "Script-only test programs without a compilation database",
    ]
    if component == "mesa":
        host_database = REPO / "vendor/mesa/build-arm64-tools/compile_commands.json"
        if host_database.is_file():
            summary["excluded_databases"] = [{"path": str(host_database),
                "entries": len(json.loads(host_database.read_text())),
                "reason": "Build-only arm64 mesa_clc/vtn_bindgen2 tools; not shipped runtime code"}]
    exclusions, selected, seen = Counter(), [], set()
    pattern = re.compile(args.file_regex) if args.file_regex else None
    component_root = REPO / ("runtime" if component == "runtime" else f"vendor/{'proton-wine' if component == 'wine' else component}")
    revision = subprocess.run(["git", "-C", str(component_root), "rev-parse", "HEAD"], capture_output=True, text=True, check=True)
    summary["source_revision"] = revision.stdout.strip()
    if args.wine_pe_only and component == "wine":
        summary["scope"] = "Wine-PE-only"
    for entry, database in raw:
        source = source_path(entry)
        if source.suffix.lower() not in LANGUAGES:
            exclusions["not-C-C++-Objective-C"] += 1
            continue
        if component == "runtime" and component_root not in source.parents:
            exclusions["outside-runtime"] += 1
            continue
        words = command_arguments(entry)
        is_wine_pe = component == "wine" and any("w64-mingw32-clang" in Path(word).name for word in words[:2])
        if is_wine_pe and not args.include_wine_pe:
            exclusions["Wine-PE-not-selected-use-full"] += 1
            continue
        if component == "wine" and args.wine_pe_only and not is_wine_pe:
            exclusions["Wine-native-not-selected-PE-only"] += 1
            continue
        if pattern and not pattern.search(str(source)):
            exclusions["file-regex"] += 1
            continue
        if not source.is_file():
            summary["results"].append({"file": str(source), "database": database,
                                       "status": "missing-source", "error": "Source file does not exist"})
            continue
        try:
            normalized = normalize_entry(entry, REPO)
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
            summary["results"].append({"file": str(source), "database": database,
                                       "status": "configuration-error", "error": str(error)})
            print(f"ERROR preparing {source}: {error}", flush=True)
            continue
        key = json.dumps(clean_entry(normalized), sort_keys=True)
        if key in seen:
            exclusions["identical-compilation-variant"] += 1
            continue
        seen.add(key)
        identity = hashlib.sha256(key.encode()).hexdigest()[:16]
        selected.append((normalized, {"id": identity, "file": str(source), "database": database,
                                     "source_sha256": hashlib.sha256(source.read_bytes()).hexdigest(),
                                     "profile": normalized.get("_profile"), "compiler": normalized.get("_compiler")}))
    summary.update(excluded=dict(exclusions), selected_variants=len(selected),
                   selected_unique_sources=len({item[1]["file"] for item in selected}))
    write_json(directory / "compile_commands.json", [clean_entry(entry) for entry, _ in selected])
    write_json(summary_path, summary)
    print(f"{component}: {len(selected)} compilation variants / {summary['selected_unique_sources']} sources; exclusions {dict(exclusions)}", flush=True)
    if not selected:
        summary.update(finished=utc_now(), infrastructure_error="No compilation variants selected")
        write_json(summary_path, summary)
        print(f"ERROR {component}: no compilation variants selected", flush=True)
        return 1
    if args.prepare_only:
        summary.update(finished=utc_now(), analysis="not-run-prepare-only")
        write_json(summary_path, summary)
        return int(bool(summary["results"]))

    def analyze(item):
        entry, result = item
        work = directory / result["id"]
        work.mkdir(exist_ok=True)
        write_json(work / "compile_commands.json", [clean_entry(entry)])
        log = work / "diagnostics.log"
        command = [tool, "--quiet", f"--config-file={REPO / '.clang-tidy'}", "-p", str(work), result["file"]]
        result.update(command=command, log=str(log))
        started = time.monotonic()
        try:
            with log.open("w") as stream:
                process = subprocess.run(command, cwd=entry["directory"], stdout=stream, stderr=subprocess.STDOUT,
                                         timeout=args.timeout)
            result.update(exit_code=process.returncode, status="analyzed" if process.returncode == 0 else "failed")
        except subprocess.TimeoutExpired:
            result.update(exit_code=None, status="timeout", error=f"Exceeded {args.timeout}s")
        except OSError as error:
            result.update(exit_code=None, status="failed", error=str(error))
        result["seconds"] = round(time.monotonic() - started, 3)
        output = log.read_text(errors="replace") if log.exists() else ""
        result["diagnostics"] = [{"file": match[0], "line": int(match[1]), "column": int(match[2]),
                                  "severity": match[3], "message": match[4], "check": match[5]}
                                 for match in DIAGNOSTIC.findall(output)]
        return result

    checkpoint = time.monotonic()
    diagnostic_index = {}
    diagnostic_counts = Counter()
    diagnostic_total = 0
    with ThreadPoolExecutor(max_workers=args.jobs) as executor:
        pending = [executor.submit(analyze, item) for item in selected]
        for index, future in enumerate(as_completed(pending), 1):
            result = future.result()
            write_json(directory / result["id"] / "result.json", result)
            records = result.pop("diagnostics")
            result["diagnostic_count"] = len(records)
            result["result_file"] = str(directory / result["id"] / "result.json")
            for record in records:
                key = tuple(record.items())
                if key not in diagnostic_index:
                    diagnostic_index[key] = {**record, "occurrences": 0, "first_log": result["log"]}
                diagnostic_index[key]["occurrences"] += 1
                diagnostic_counts[record["check"]] += 1
            diagnostic_total += len(records)
            summary["results"].append(result)
            print(f"[{component} {index}/{len(selected)}] {result['status']} {result['seconds']}s {result['file']}", flush=True)
            if index % 100 == 0 or time.monotonic() - checkpoint > 30:
                write_json(summary_path, summary)
                checkpoint = time.monotonic()
    counts = Counter(result["status"] for result in summary["results"])
    write_json(directory / "diagnostics.json", list(diagnostic_index.values()))
    summary.update(finished=utc_now(), counts=dict(counts), diagnostic_occurrences=diagnostic_total,
                   unique_diagnostics=len(diagnostic_index), diagnostics_file=str(directory / "diagnostics.json"),
                   checks=dict(diagnostic_counts))
    write_json(summary_path, summary)
    print(f"{component} complete: {dict(counts)}, {len(diagnostic_index)} unique diagnostics; {summary_path}", flush=True)
    return int(any(status != "analyzed" for status in counts))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("scope", choices=COMPONENTS + ("core", "full", "all"))
    parser.add_argument("file_regex", nargs="?", help="Optional regex against absolute source paths")
    parser.add_argument("--include-wine-pe", action="store_true", help="Include every Wine PE compilation variant")
    parser.add_argument("--wine-pe-only", action="store_true", help="Analyze only Wine PE variants (separate report after a native scan)")
    parser.add_argument("--jobs", type=int, default=1, help="Concurrent TUs; default 1 to bound analyzer memory")
    parser.add_argument("--timeout", type=int, default=180, help="Seconds per TU; timeouts are reported as failures")
    parser.add_argument("--build-dir", type=Path, default=REPO / "build/cmake")
    parser.add_argument("--output-dir", type=Path, default=REPO / "build/tidy")
    parser.add_argument("--clang-tidy", default=os.environ.get("CLANG_TIDY"), help="Explicit analyzer executable (capabilities checked)")
    parser.add_argument("--prepare-only", action="store_true", help="Normalize databases and report selection without analysis")
    args = parser.parse_args()
    if args.jobs < 1 or args.timeout < 1:
        parser.error("--jobs and --timeout must be positive")
    args.output_dir = args.output_dir.resolve()
    args.build_dir = args.build_dir.resolve()
    if args.wine_pe_only and args.scope != "wine":
        parser.error("--wine-pe-only requires scope wine")
    args.include_wine_pe |= args.scope in ("full", "all") or args.wine_pe_only
    if args.prepare_only:
        tool, version, rejected = "not-run", "not-run", []
    else:
        try:
            tool, version, rejected = choose_tool(args.clang_tidy)
        except RuntimeError as error:
            parser.exit(2, f"ERROR: {error}\n")
        print(f"Analyzer: {tool}\n{version}", flush=True)
        for reason in rejected:
            print(f"Analyzer candidate skipped: {reason}", flush=True)
    components = COMPONENTS if args.scope in ("core", "full", "all") else (args.scope,)
    failed = 0
    for component in components:
        failed |= scan_component(component, args, tool, version, rejected)
    return failed


if __name__ == "__main__":
    sys.exit(main())
