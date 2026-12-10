import contextlib
import json
import os
from pathlib import Path
import shutil
import socket
import sqlite3
import struct
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
TRACKER = Path(os.environ.get("CARRACHO_TRACKER_TEST_BINARY", ROOT / ".build/linux/carracho-tracker"))
SERVER = ROOT / ".build/linux/carracho-server"
LOOPBACK = "127.0.0.1"
PRIVATE_FLAGS = 0x00C00000


def available_port():
    with socket.socket() as sock:
        sock.bind((LOOPBACK, 0))
        return sock.getsockname()[1]


def wait_for(check, *, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            if check():
                return
        except ConnectionRefusedError:
            pass
        time.sleep(0.05)
    raise AssertionError("timed out waiting for expected tracker state")


@contextlib.contextmanager
def process(command, *, env=None):
    with tempfile.TemporaryFile() as logs:
        child = subprocess.Popen(command, env=env, stdout=logs, stderr=logs)
        try:
            yield
        except Exception:
            logs.seek(0)
            print(logs.read().decode(errors="replace"))
            raise
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()


def list_servers(tracker_port):
    with socket.create_connection((LOOPBACK, tracker_port), timeout=1) as client:
        client.sendall(b"CTQ\x01QLI")
        with client.makefile("rb") as wire:
            count, = struct.unpack("!I", wire.read(4))
            entries = []
            for _ in range(count):
                length = wire.read(1)[0]
                record = wire.read(length)
                ip = socket.inet_ntoa(record[:4])
                port, name_length = struct.unpack_from("!HB", record, 4)
                name = record[7:7 + name_length].decode("mac_roman")
                description_offset = 7 + name_length
                flags_offset = description_offset + 1 + record[description_offset] + 2
                flags, = struct.unpack_from("!I", record, flags_offset)
                entries.append((ip, port, name, flags))
            return entries


def register(tracker_port, server_port, name, *, udp=False):
    encoded_name = name.encode("mac_roman")
    # The payload address is intentionally different from the connection source.
    wire = (b"CTT\x01" + socket.inet_aton("192.0.2.10") + struct.pack("!HB", server_port, len(encoded_name))
            + encoded_name + b"\0" + struct.pack("!HI", 0, PRIVATE_FLAGS))
    if udp:
        with socket.socket(type=socket.SOCK_DGRAM) as client:
            client.sendto(wire, (LOOPBACK, tracker_port))
    else:
        with socket.create_connection((LOOPBACK, tracker_port), timeout=1) as client:
            client.sendall(wire)
            client.shutdown(socket.SHUT_WR)
            assert client.recv(1) == b""


class TrackerRegistrationTests(unittest.TestCase):
    def test_tracker_lists_only_approved_servers_that_speak_carracho(self):
        tracker_port = available_port()
        server_port = available_port()
        with tempfile.TemporaryDirectory() as directory, socket.socket() as impostor:
            root = Path(directory)
            native_server = root / "carracho-server"
            shutil.copy2(SERVER, native_server)
            config = root / "server.json"
            config.write_text(json.dumps({
                "serverName": "Private test server",
                "serverPort": server_port,
                "filesRoot": "Files",
                "authenticationMode": "modernOnly",
            }))
            subprocess.run(
                [native_server, "--config", config, "--init-admin", "test-admin", "--password-stdin"],
                input=b"tracker-test-only-password\n", capture_output=True, check=True,
            )
            with contextlib.closing(sqlite3.connect(root / "db/server.db")) as db, db:
                self.assertEqual(db.execute("DELETE FROM accounts WHERE login = 'anonymous'").rowcount, 1)

            impostor.bind((LOOPBACK, 0))
            impostor.listen()
            impostor.settimeout(3)
            impostor_port = impostor.getsockname()[1]
            approved = f"{LOOPBACK}:{server_port},{LOOPBACK}:{impostor_port}"
            env = dict(os.environ, CARRACHO_TRACKER_APPROVED_ENDPOINTS=approved)
            with process([native_server, "--config", config]), process([TRACKER, "--port", str(tracker_port)], env=env):
                wait_for(lambda: list_servers(tracker_port) == [])

                def private_server_is_ready():
                    with socket.create_connection((LOOPBACK, server_port), timeout=1):
                        return True

                wait_for(private_server_is_ready)
                register(tracker_port, server_port, "Private TCP")
                wait_for(lambda: list_servers(tracker_port) == [(LOOPBACK, server_port, "Private TCP", PRIVATE_FLAGS)])

                register(tracker_port, impostor_port, "Wrong protocol", udp=True)
                for version in (2, 1):
                    with impostor.accept()[0] as connection:
                        with connection.makefile("rb") as wire:
                            self.assertEqual(wire.read(13), b"TCPCARRACHO\0" + bytes([version]))
                        # A correct hello without a valid Carracho challenge also fails verification.
                        connection.sendall(b"TCPCARRACHO\0\x02" + struct.pack("!I", 8) + b"\0" * 8)

                register(tracker_port, server_port, "Private UDP", udp=True)
                wait_for(lambda: list_servers(tracker_port) == [(LOOPBACK, server_port, "Private UDP", PRIVATE_FLAGS)])

            # Restarting with no approved endpoints must reject the same genuine server.
            with process([native_server, "--config", config]), process(
                [TRACKER, "--port", str(tracker_port)], env=dict(env, CARRACHO_TRACKER_APPROVED_ENDPOINTS="")
            ):
                wait_for(lambda: list_servers(tracker_port) == [])
                register(tracker_port, server_port, "Unapproved TCP")
                register(tracker_port, server_port, "Unapproved UDP", udp=True)
                deadline = time.monotonic() + 0.5
                while time.monotonic() < deadline:
                    self.assertEqual(list_servers(tracker_port), [])
                    time.sleep(0.05)


if __name__ == "__main__":
    unittest.main()
