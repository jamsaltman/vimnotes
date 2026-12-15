#!/usr/bin/env python3
"""Exercise a packaged Vimnotes build in a native macOS login session."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import time


def main():
    project = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=project / "dist" / "Vimnotes Margins.app")
    parser.add_argument("--output", type=Path, help="Keep the report at this path")
    args = parser.parse_args()
    executable = args.app.resolve() / "Contents" / "MacOS" / "Vimnotes"
    if not executable.is_file():
        parser.error("Build the app with scripts/build-app.sh first.")
    with tempfile.TemporaryDirectory(prefix="vimnotes-benchmark-") as temporary:
        base = Path(temporary)
        workspace = base / "repo"
        output = args.output.resolve() if args.output else base / "result.json"
        env = {**os.environ, "XDG_STATE_HOME": str(base / "state"), "XDG_CACHE_HOME": str(base / "cache")}
        subprocess.run([executable, "--prepare-benchmark", workspace], check=True, env=env)
        subprocess.run(["git", "init", "--quiet", workspace], check=True)
        env["VIMNOTES_BENCHMARK_LAUNCH_EPOCH"] = str(time.time())
        subprocess.run([executable, "--benchmark", workspace, output], check=True, env=env, timeout=90)


if __name__ == "__main__":
    main()
