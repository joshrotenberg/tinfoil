#!/usr/bin/env python3
"""Interactive stdio probe. Set HEXPM_LIVE=1 to check HTTPS and native library paths. Pass the executable followed by its arguments."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

PROTOCOL = "2025-11-25"
VERSION = os.environ.get("HEXPM_EXPECT_VERSION", "0.3.10")
TOOLS = set("""
    alternatives audit audit_mix_deps compare dep_tree dependencies doc_item docs downloads
    features health info owners readme release search search_docs toolbox_category toolbox_group
    toolbox_groups toolbox_search toolbox_trending upgrade_check versions
""".split())


def check(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def check_loaded_libraries(pid):
    cache = Path(os.environ["TINFOIL_CACHE_DIR"]).resolve()
    if sys.platform == "linux":
        # A single image has several mappings. Keep spaces in the pathname.
        rows = Path(f"/proc/{pid}/maps").read_text().splitlines()
        paths = {Path(parts[5]) for row in rows if len(parts := row.split(None, 5)) == 6
                 and parts[5].startswith("/")}
        for lib in ("beam.smp", "crypto.so"):
            matches = [path for path in paths if path.name == lib]
            check(len(matches) == 1 and cache in matches[0].parents, (lib, matches))
        crypto = [p for p in paths if p.name.startswith("libcrypto.so")]
        check(len(crypto) == 1 and crypto[0].name == "libcrypto.so.3"
              and crypto[0].parent in (Path("/usr/lib/x86_64-linux-gnu"), Path("/lib/x86_64-linux-gnu")), crypto)
        print("PASS live Hex lookup with bundled ERTS and crypto NIF and system OpenSSL 3")
        return

    paths = subprocess.check_output(
        ["/usr/sbin/lsof", "-nP", "-Fn", "-p", str(pid)], text=True, timeout=4)
    paths = [Path(line[1:]) for line in paths.splitlines() if line.startswith("n/")]
    external = [p for p in paths if str(p).startswith(("/opt/homebrew/", "/usr/local/"))
                and p.suffix in (".so", ".dylib")]
    check(not external, external)
    crypto = [p for p in paths if p.match("libcrypto*.dylib")]
    check(len(crypto) == 1 and crypto[0].name in ("libcrypto.3.dylib", "libcrypto.4.dylib"), crypto)
    for lib in ["beam.smp", "crypto.so", crypto[0].name, "legacy.dylib"]:
        matches = [path for path in paths if path.name == lib]
        check(len(matches) == 1 and cache in matches[0].parents, (lib, matches))
    print("PASS live Hex lookup, ERTS, crypto NIF, OpenSSL and provider loaded from cache")


def probe(argv):
    stop = os.environ.get("HEXPM_SHUTDOWN", "EOF")
    check(stop in ("EOF", "SIGINT", "SIGTERM"), stop)
    live = os.environ.get("HEXPM_LIVE") == "1"
    start = time.monotonic()
    phase = "start"

    def timeout(*_):
        raise TimeoutError("stdio deadline exceeded")

    def send(method, params, request_id=None):
        nonlocal phase
        phase = method
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if request_id is not None:
            message["id"] = request_id
        proc.stdin.write((json.dumps(message) + "\n").encode())
        proc.stdin.flush()
        if request_id is None:
            return
        # Wait for each response before sending the next request, as an MCP client does.
        line = proc.stdout.readline(1 << 20)
        check(line.endswith(b"\n"), f"missing complete response, stdout={line[:400]!r}")
        try:
            reply = json.loads(line)
        except ValueError as exc:
            raise RuntimeError(f"non-JSON stdout {line[:400]!r}") from exc
        check(reply.get("jsonrpc") == "2.0" and reply.get("id") == request_id
              and "result" in reply and "error" not in reply, str(reply)[:500])
        return reply["result"]

    with tempfile.TemporaryFile() as errors:
        proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=errors, start_new_session=True)
        signal.signal(signal.SIGALRM, timeout)
        signal.alarm(20)
        try:
            response = send("initialize", {
                "protocolVersion": PROTOCOL, "capabilities": {},
                "clientInfo": {"name": "tinfoil-spike", "version": "1"},
            }, 1)
            initialized = time.monotonic()
            info = response["serverInfo"]
            check(response["protocolVersion"] == PROTOCOL, response["protocolVersion"])
            check(info["name"] == "hexpm-mcp" and info["version"] == VERSION, info)
            send("notifications/initialized", {})
            catalog = send("tools/list", {}, 2)
            names = [tool["name"] for tool in catalog["tools"]]
            check(sorted(names) == sorted(TOOLS) and not catalog.get("nextCursor"), names)

            # A valid call with one package reaches the tool's local domain check
            # before the first network lookup. A rendered prompt tests success too.
            result = send("tools/call", {"name": "compare", "arguments": {"packages": "ecto"}}, 3)
            check(result.get("isError") is True and
                  "at least 2 package names" in result["content"][0]["text"], result)
            prompt = send("prompts/get", {"name": "analyze_package", "arguments": {"name": "ecto"}}, 4)
            check('package "ecto"' in prompt["messages"][0]["content"]["text"], prompt)

            if live:
                result = send("tools/call", {"name": "info", "arguments": {"name": "tinfoil"}}, 5)
                check(not result.get("isError") and "# tinfoil" in result["content"][0]["text"], result)
                phase = "native library paths"
                check_loaded_libraries(proc.pid)

            phase = stop
            signal.alarm(5)
            if stop == "EOF":
                proc.stdin.close()
            else:
                proc.send_signal(getattr(signal, stop))
            trailing = proc.stdout.read(4096)
            check(not trailing, f"unexpected trailing stdout {trailing!r}")
            expected = -signal.SIGINT if stop == "SIGINT" else 0
            check(proc.wait() == expected, f"status {proc.returncode}")
            signal.alarm(0)
        except BaseException as exc:
            signal.alarm(0)
            status = proc.poll()
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait(timeout=3)
            raise RuntimeError(f"{phase}: {exc} (status before cleanup={status})") from exc
        finally:
            errors.seek(0)
            stderr = errors.read(4096)
            if stderr:
                print("server stderr:", stderr.decode(errors="replace"), file=sys.stderr)
        print(f"PASS hexpm-mcp {VERSION}, MCP {PROTOCOL}, {len(names)} tools, "
              f"compare validation, prompt, {stop} status {proc.returncode}, init {(initialized-start)*1000:.0f} ms, "
              f"total {(time.monotonic()-start)*1000:.0f} ms, stderr={'present' if stderr else 'empty'}")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("usage: check_hexpm.py PROGRAM [ARGS ...]")
    try:
        probe(sys.argv[1:])
    except Exception as error:
        sys.exit(f"FAIL {error}")
