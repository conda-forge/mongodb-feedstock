"""Check the packaged MongoDB 9 JavaScript engine and execute a server-side function."""

import json
import socket
import subprocess
import tempfile

from pymongo import MongoClient

for binary in ("mongod", "mongos"):
    version = subprocess.check_output([binary, "--version"], text=True, timeout=30)
    print(version)
    engine = json.loads(version.partition("Build Info:")[2])["javascriptEngine"]
    if engine != "mozjs-wasm":
        raise RuntimeError(f"{binary} reports {engine!r}, expected mozjs-wasm")


def check_wasmtime(client):
    # This parameter is only registered when the Wasmtime engine is linked.
    client.admin.command("getParameter", 1, wasmtimeStoreMemoryLimitMB=1)
    function = {"lang": "js", "body": "function(n) { return n * 2; }", "args": ["$n"]}
    pipeline = [
        {"$documents": [{"n": 21}]},
        {"$project": {"_id": 0, "answer": {"$function": function}}},
    ]
    result = list(client.test.aggregate(pipeline))
    if result != [{"answer": 42}]:
        raise RuntimeError(f"Unexpected server-side JavaScript result: {result!r}")


with tempfile.TemporaryDirectory() as dbpath:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]

    cmd = ["mongod", "--bind_ip", "127.0.0.1", "--port", str(port), "--dbpath", dbpath]
    with subprocess.Popen(cmd) as server:
        try:
            with MongoClient(
                "127.0.0.1", port, directConnection=True,
                serverSelectionTimeoutMS=30000, socketTimeoutMS=30000,
            ) as client:
                check_wasmtime(client)
        finally:
            server.terminate()
            try:
                server.wait(timeout=30)
            except subprocess.TimeoutExpired:
                server.kill()
