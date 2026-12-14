#!/usr/bin/env python3
"""Host side of scripts/test-virtio.sh.

  serve DOWNFILE        port 8001 sends DOWNFILE then closes; port 8002 reads
                        until EOF and writes "<bytes> <sha256>" to up.result
  echo PORT NBYTES      connect to 127.0.0.1:PORT (QEMU hostfwd to the
                        unikernel's echo port), send NBYTES of random data while
                        reading the echo back; print PASS/FAIL
"""
import hashlib
import os
import socket
import sys
import threading


def serve(downfile):
    data = open(downfile, "rb").read()

    def down():
        s = socket.socket()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", 8001))
        s.listen(4)
        while True:
            c, _ = s.accept()
            c.sendall(data)
            c.close()

    def up():
        s = socket.socket()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", 8002))
        s.listen(4)
        while True:
            c, _ = s.accept()
            h, n = hashlib.sha256(), 0
            while True:
                b = c.recv(65536)
                if not b:
                    break
                h.update(b)
                n += len(b)
            c.close()
            with open("up.result", "w") as f:
                f.write(f"{n} {h.hexdigest()}\n")

    threading.Thread(target=down, daemon=True).start()
    up()


def echo(port, nbytes):
    payload = os.urandom(nbytes)
    s = socket.create_connection(("127.0.0.1", port), timeout=120)
    got = bytearray()

    def reader():
        while len(got) < nbytes:
            b = s.recv(65536)
            if not b:
                break
            got.extend(b)

    t = threading.Thread(target=reader)
    t.start()
    s.sendall(payload)
    t.join(timeout=300)
    s.close()
    ok = bytes(got) == payload
    print(f"echo {'PASS' if ok else 'FAIL'} sent={nbytes} received={len(got)}")
    return 0 if ok else 1


if __name__ == "__main__":
    if sys.argv[1] == "serve":
        serve(sys.argv[2])
    else:
        sys.exit(echo(int(sys.argv[2]), int(sys.argv[3])))
