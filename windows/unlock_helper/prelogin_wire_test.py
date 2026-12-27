"""Run with the compiled prelogin_wire_test.exe path. Only synthetic, loopback data."""
import base64
import hashlib
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile

fixture = Path(__file__).parent / "testdata/gson-client-info.json"
upgrade = (b"GET /automation HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
           b"Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
           b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")


def send(sock, payload):
    body = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
    mask = os.urandom(4)
    size = len(body)
    header = bytes([0x81, 128 + size]) if size < 126 else b"\x81\xfe" + size.to_bytes(2, "big")
    sock.sendall(header + mask + bytes(c ^ mask[i % 4] for i, c in enumerate(body)))


def receive(sock):
    def read(n):
        data = b""
        while len(data) < n:
            more = sock.recv(n - len(data))
            if not more:
                raise EOFError("incomplete TLS response")
            data += more
        return data
    opcode, size = read(2)
    assert opcode == 129
    if size == 126:
        size = int.from_bytes(read(2), "big")
    return json.loads(read(size))


def run(server):
    port, pin, certificate = server.stdout.readline().split()
    address = ("127.0.0.1", int(port))
    der = base64.b64decode(certificate)
    assert hashlib.sha256(der).hexdigest() == pin
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.load_verify_locations(cadata=ssl.DER_cert_to_PEM_cert(der))
    hostname = pin[:48] + ".autonion.invalid"

    def connect():
        sock = context.wrap_socket(socket.create_connection(address, 6), server_hostname=hostname)
        assert hashlib.sha256(sock.getpeercert(True)).hexdigest() == pin
        sock.sendall(upgrade[:12])
        sock.sendall(upgrade[12:])
        assert b"101 Switching Protocols" in sock.recv(4096)
        return sock

    with socket.create_connection(address, 5) as sock:
        sock.sendall(upgrade)
        try:
            assert b"101 Switching Protocols" not in sock.recv(4096)
        except ConnectionResetError:
            pass
    with connect() as sock:
        print("Encrypted", sock.version(), "hostname and certificate verified")
        send(sock, fixture.read_bytes())
        auth = receive(sock)
        assert auth["status"] == "authenticated" and auth["prelogin"]
        assert auth["agent_id"] == "agent-a" and auth["min_companion_version"] == "1.2.0"
        send(sock, {"type": "list_flows", "transactionId": "fresh-boot"})
        flows = receive(sock)
        assert flows["type"] == "flow_list_response" and flows["transactionId"] == "fresh-boot"
        assert all(name in str(flows) for name in ("unlock-one", "unlock-two"))
        send(sock, {"type": "trigger_flow", "flowId": "unlock-one", "transactionId": "synthetic"})
        assert receive(sock)["status"] == "started"
        result = receive(sock)
        assert result["status"] == "completed" and result["isFinal"]
        send(sock, {"type": "trigger_flow", "flowId": "unlock-two"})
        assert receive(sock)["status"] == "failed"
        print("revoke", file=server.stdin, flush=True)
        assert server.stdout.readline().strip() == "ok"
        send(sock, {"type": "list_flows"})
        assert receive(sock)["status"] == "pairing_revoked"
    print("restore", file=server.stdin, flush=True)
    assert server.stdout.readline().strip() == "ok"
    context.maximum_version = ssl.TLSVersion.TLSv1_2
    with connect() as sock:
        send(sock, {"type": "client_info", "deviceId": "synthetic-phone", "deviceSecret": "wrong"})
        assert receive(sock)["status"] == "authentication_failed"
    print("PASS: plaintext refused, verified TLS, fresh boot, simulated unlock, missing credential, revocation, wrong token")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        with subprocess.Popen([str(Path(sys.argv[1]).resolve()), str(fixture.resolve())], cwd=tmp,
                              text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
            try:
                run(process)
            finally:
                process.stdin.close()
                process.wait(timeout=10)
            assert process.returncode == 0
