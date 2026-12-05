#!/usr/bin/env python3
"""Compare Unity UDP receiver revisions on macOS without starting Unity Editor."""

import argparse
import json
import os
import re
import selectors
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
RUNTIME = REPO / "Unity/com.xdxd-lab.multitouchkit/Runtime"
TRANSPORT = RUNTIME / "Transports/UdpTransport.cs"


def build(scripting, root, env, base):
    baseline = root / "baseline.cs"
    baseline.write_bytes(subprocess.check_output(
        ["git", "show", f"{base}:{TRANSPORT.relative_to(REPO)}"], cwd=REPO, env=env, timeout=10
    ))
    api = scripting / "UnityReferenceAssemblies/unity-4.8-api"
    versions = scripting / "NetCoreRuntime/shared/Microsoft.NETCore.App"
    version = max((p.name for p in versions.iterdir() if re.fullmatch(r"\d+\.\d+\.\d+", p.name)),
                  key=lambda name: tuple(map(int, name.split("."))))
    for name, source in (("base", baseline), ("candidate", TRANSPORT)):
        out = root / name
        out.mkdir()
        subprocess.run(
            [scripting / "NetCoreRuntime/dotnet", scripting / "DotNetSdkRoslyn/csc.dll",
             "-nologo", "-noconfig", "-nostdlib", "-optimize+", "-warnaserror+", "-target:exe", "-langversion:9",
             *(f"-r:{api / dll}" for dll in ("mscorlib.dll", "System.dll", "System.Core.dll")),
             f"-out:{out / 'UdpPerf.exe'}", HERE / "UdpPerf.cs", HERE.parent / "UnityEngineStub.cs",
             RUNTIME / "MultiTouchTouch.cs", RUNTIME / "Transports/IMultiTouchTransport.cs",
             RUNTIME / "Transports/TouchFrameJsonParser.cs", source],
            env=env, check=True, timeout=30
        )
        (out / "UdpPerf.runtimeconfig.json").write_text(json.dumps({
            "runtimeOptions": {"framework": {"name": "Microsoft.NETCore.App", "version": version}}
        }))


def stop(process):
    if process.poll() is None:
        process.terminate()
    try:
        return process.wait(timeout=4)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=4)
        raise


def read_port(pipe):
    # The probe announces the endpoint in one short write. Avoid an unbounded readline.
    with selectors.DefaultSelector() as selector:
        selector.register(pipe, selectors.EVENT_READ)
        if not selector.select(timeout=5):
            raise TimeoutError("UDP probe did not announce its endpoint")
        line = os.read(pipe.fileno(), 64)
    match = re.fullmatch(rb"READY ([0-9]+)\r?\n", line)
    if not match:
        raise RuntimeError(f"Unexpected endpoint announcement: {line!r}")
    return int(match[1])


def run(variant, runtime, mode, seconds, server, root, env):
    probe = subprocess.Popen(
        [runtime, root / variant / "UdpPerf.exe", mode, str(seconds)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env
    )
    server_process = None
    try:
        port = read_port(probe.stdout)
        if mode == "active":
            server_process = subprocess.Popen(
                [server, "--simulate", "--no-ws", "--no-tuio", "--udp", f"127.0.0.1:{port}"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env
            )
        output, error = probe.communicate(timeout=seconds + 12)
        if probe.returncode:
            raise RuntimeError(f"UDP probe exit {probe.returncode}: {output!r} {error!r}")
        active = mode == "active"
        tag, *values = output.decode().split()
        keys = (["frames", "seq_gaps", "completed_short_taps", "p50_us", "p95_us", "p99_us"] if active
                else ["elapsed_s", "cpu_ms", "allocated_bytes", "timeout_exceptions"])
        if tag != ("ACTIVE" if active else "IDLE") or len(values) != len(keys):
            raise RuntimeError(f"Invalid probe output: {output!r}")
        return dict(variant=variant, mode=mode,
                    **{key: None if val == "-" else float(val) for key, val in zip(keys, values)})
    finally:
        try:
            if server_process is not None and stop(server_process) != 0:
                raise RuntimeError(f"mtk-server exit {server_process.returncode}")
        finally:
            try:
                stop(probe)
            finally:
                probe.stdout.close()
                probe.stderr.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--editor", type=Path, required=True, help="Installed Unity.app (compiler/runtime only)")
    parser.add_argument("--base", required=True, help="Commit with comparison UdpTransport.cs")
    parser.add_argument("--runtime", choices=["dotnet", "mono"], default="dotnet")
    parser.add_argument("--mode", choices=["idle", "idle-exceptions", "active"], default="idle")
    parser.add_argument("--server", type=Path, help="Identical release mtk-server binary for the active comparisons")
    parser.add_argument("--seconds", type=int, default=8)
    parser.add_argument("--pairs", type=int, default=5)
    args = parser.parse_args()
    if args.seconds < 2 or args.pairs < 1:
        parser.error("Use at least two seconds and one pair")
    if args.mode == "active":
        if args.server is None or not args.server.is_file():
            parser.error("Provide a release mtk-server binary with --server")
        args.server = args.server.resolve()
    if args.mode == "idle-exceptions" and args.runtime == "mono":
        parser.error("FirstChanceException observation requires the offline CoreCLR runtime")
    scripting = args.editor.resolve() / "Contents/Resources/Scripting"
    runtime = scripting / {"dotnet": "NetCoreRuntime/dotnet", "mono": "MonoBleedingEdge/bin/mono"}[args.runtime]
    with tempfile.TemporaryDirectory(prefix="mtk-udp-perf-") as tmp:
        root = Path(tmp)
        for name in ("home", "tmp", "cache"):
            (root / name).mkdir()
        env = {key: value for key, value in os.environ.items() if not key.startswith("MTK_")}
        env.update(HOME=str(root / "home"), TMPDIR=str(root / "tmp"), XDG_CACHE_HOME=str(root / "cache"),
                   DOTNET_CLI_HOME=str(root / "home"), MTK_CALIBRATION="off")
        build(scripting, root, env, args.base)
        for pair in range(args.pairs):
            order = ("base", "candidate") if pair % 2 == 0 else ("candidate", "base")
            for variant in order:
                result = run(variant, runtime, args.mode, args.seconds, args.server, root, env)
                print(json.dumps(dict(pair=pair + 1, runtime=args.runtime, **result)), flush=True)


if __name__ == "__main__":
    main()
