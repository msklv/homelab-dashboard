"""Optional macOS integration check. Run with uv run scripts/check_controlmaster.py."""
# /// script
# requires-python = ">=3.10"
# dependencies = ["asyncssh==2.21.1"]
# ///
import asyncio
import socket
import tempfile
from pathlib import Path

import asyncssh


async def check(directory):
    runner = Path(__file__).resolve().parents[1] / ".build/debug/Check"
    host = asyncssh.generate_private_key("ssh-ed25519")
    client = asyncssh.generate_private_key("ssh-ed25519")
    client.write_private_key(directory / "client")
    (directory / "client").chmod(0o600)
    connections = []
    sessions = []

    class Server(asyncssh.SSHServer):
        def connection_made(self, conn):
            connections.append(conn)

        def public_key_auth_supported(self):
            return True

        def validate_public_key(self, username, key):
            return username == "fixture" and key == client.convert_to_public()

    async def respond(process):
        sessions.append(process.command)
        process.stdout.write("HL_OS=linux\n")
        process.exit(0)

    async def listen(port):
        return await asyncssh.listen("127.0.0.1", port, server_factory=Server,
                                     server_host_keys=[host], process_factory=respond)

    listener = await listen(0)
    port = listener.get_port()
    (directory / "known").write_bytes(f"[127.0.0.1]:{port} ".encode() + host.export_public_key())

    async def probe(expected=0):
        proc = await asyncio.create_subprocess_exec(
            runner, "--loopback-probe", str(port), cwd=directory,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
        try:
            output, _ = await asyncio.wait_for(proc.communicate(), timeout=10)
        except asyncio.TimeoutError:
            proc.kill()
            await proc.wait()
            raise
        if proc.returncode != expected:
            raise AssertionError(f"probe exited {proc.returncode}: {output!r}")

    async def shutdown():
        listener.close()
        for conn in connections:
            conn.abort()
            await asyncio.wait_for(conn.wait_closed(), timeout=3)
        await asyncio.wait_for(listener.wait_closed(), timeout=3)

    try:
        await probe()
        await probe()
        assert len(connections) == 1 and len(sessions) == 2, "connection was not reused"
        control, = [path for path in directory.iterdir() if path.is_socket()]
        await shutdown()
        for _ in range(100):
            if not control.exists():
                break
            await asyncio.sleep(0.02)
        assert not control.exists(), "master did not exit after disconnect"
        await probe(expected=1)
        listener = await listen(port)
        # A Unix socket with no listener models a master which exited uncleanly.
        with socket.socket(socket.AF_UNIX) as stale:
            stale.bind(str(control))
        await probe()
        await probe()
        assert len(connections) == 2 and len(sessions) == 4, "reconnection was not reused"
        assert control.is_socket(), "master did not replace stale socket"
        print("PASS: reuse, disconnect, outage, restart, stale socket and reuse after recovery")
    finally:
        await shutdown()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="h") as tmp:
        asyncio.run(check(Path(tmp)))
