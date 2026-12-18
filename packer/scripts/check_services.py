from http.client import HTTPSConnection
from pathlib import Path
import ssl
import subprocess
import sys
import time

work = Path(sys.argv[1])
sandbox = ["/usr/bin/sandbox-exec", "-p", sys.argv[2]]

runtime = work / "run here"
isolated = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
certificate = work / "certificate.pem"
tls = ssl.create_default_context(cafile=str(certificate))


def check_https(port, message, pid, cache):
    conn = HTTPSConnection("localhost", port, timeout=5, context=tls)
    try:
        conn.request("GET", "/")
        response = conn.getresponse()
        assert response.status == 200
        assert response.read().decode() == f"hello from Erlang TLS: {message}\n"
    finally:
        conn.close()
    mappings = subprocess.check_output(
        ["/usr/sbin/lsof", "-nP", "-Fn", "-p", str(pid)], text=True, timeout=5
    )
    paths = {Path(line[1:]) for line in mappings.splitlines() if line.startswith("n/")}
    assert not any(str(p).startswith(("/opt/homebrew/", "/usr/local/")) for p in paths)
    crypto = [p for p in paths if p.match("libcrypto*.dylib")]
    assert len(crypto) == 1 and crypto[0].name in {"libcrypto.3.dylib", "libcrypto.4.dylib"}
    for lib in ("beam.smp", "crypto.so", crypto[0].name, "legacy.dylib"):
        found = [p for p in paths if p.name == lib]
        assert len(found) == 1 and cache in found[0].parents, (lib, found)


for name, kind in [("mix_service", "mix"), ("rebar_service", "relx")]:
    home = work / (name + "-home")
    home.mkdir()
    live = work / (name + "-runtime")
    live.mkdir()
    cache = work / (name + "-cache")
    env = {
        **isolated,
        "HOME": str(home),
        "TINFOIL_CACHE_DIR": str(cache),
        "RELEASE_DISTRIBUTION": "none",
        "RELX_OUT_FILE_PATH": str(live),
        "TINFOIL_TEST_CERT": str(certificate),
        "TINFOIL_TEST_KEY": str(work / "key.pem"),
    }
    if kind == "relx":
        # Keep the distribution listener on loopback with an OS-assigned port.
        # This lets the artifact test start without an auxiliary EPMD process.
        env["ERL_AFLAGS"] = (
            "-start_epmd false -kernel erl_epmd_node_listen_port 0 "
            "inet_dist_use_interface {127,0,0,1}"
        )
    for state in ("cold", "warm"):
        message = state + " runtime config"
        log_path = work / (name + ".log")
        with log_path.open("w") as log:
            with subprocess.Popen(
                sandbox + [str(runtime / (name + " executable"))],
                cwd=runtime,
                env={**env, "TINFOIL_SERVICE_MESSAGE": message},
                stdout=log,
                stderr=subprocess.STDOUT,
            ) as proc:
                try:
                    prefix = f"{kind} ready {proc.pid} "
                    for _ in range(120):
                        output = log_path.read_text(errors="replace")
                        ready = next((line[len(prefix):] for line in output.splitlines()
                                      if line.startswith(prefix)), None)
                        if ready is not None and proc.poll() is None:
                            break
                        if proc.poll() is not None:
                            raise RuntimeError(f"{name} exited early: {output}")
                        time.sleep(0.1)
                    else:
                        raise RuntimeError(f"{name} did not become ready: {output}")
                    if kind == "relx":
                        tls_port, _, config_message = ready.partition(" ")
                        assert config_message == message, ready
                        check_https(int(tls_port), message, proc.pid, cache)
                        print(f"PASS {kind} {state} HTTPS and legacy provider from cache")
                    else:
                        assert ready == message, ready
                    proc.terminate()
                    if proc.wait(timeout=10) != 0:
                        raise RuntimeError(
                            f"{name} did not stop cleanly: {log_path.read_text(errors='replace')}"
                        )
                finally:
                    if proc.poll() is None:
                        proc.kill()
                print(f"PASS {kind} {state} start, original PID, runtime config and SIGTERM")
