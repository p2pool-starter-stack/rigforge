#!/usr/bin/env python3
import select
import socket
import struct
import sys
import threading


def recv_exact(conn, n):
    data = b""
    while len(data) < n:
        chunk = conn.recv(n - len(data))
        if not chunk:
            raise OSError("short read")
        data += chunk
    return data


def pump(a, b):
    socks = [a, b]
    while True:
        ready, _, _ = select.select(socks, [], [], 120)
        if not ready:
            return
        for s in ready:
            data = s.recv(65536)
            if not data:
                return
            (b if s is a else a).sendall(data)


def handle(conn, log_path, log_lock):
    upstream = None
    try:
        ver, nmethods = recv_exact(conn, 2)
        recv_exact(conn, nmethods)
        if ver != 5:
            return
        conn.sendall(b"\x05\x00")
        ver, cmd, _, atyp = recv_exact(conn, 4)
        if cmd != 1:
            conn.sendall(b"\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00")
            return
        if atyp == 3:
            host = recv_exact(conn, recv_exact(conn, 1)[0]).decode("ascii")
        elif atyp == 1:
            host = socket.inet_ntoa(recv_exact(conn, 4))
        elif atyp == 4:
            host = socket.inet_ntop(socket.AF_INET6, recv_exact(conn, 16))
        else:
            return
        (port,) = struct.unpack("!H", recv_exact(conn, 2))
        try:
            upstream = socket.create_connection((host, port), timeout=30)
        except OSError:
            conn.sendall(b"\x05\x04\x00\x01\x00\x00\x00\x00\x00\x00")
            return
        with log_lock, open(log_path, "a") as log:
            log.write("%s %s:%d %s\n" % ("CONNECT", host, port, "atyp=%d" % atyp))
        conn.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
        pump(conn, upstream)
    except OSError:
        pass
    finally:
        conn.close()
        if upstream is not None:
            upstream.close()


def main():
    if len(sys.argv) != 3:
        sys.stderr.write("usage: socks5-proxy.py <port> <log-file>\n")
        return 2
    port, log_path = int(sys.argv[1]), sys.argv[2]
    open(log_path, "a").close()
    server = socket.socket()
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", port))
    server.listen(64)
    log_lock = threading.Lock()
    while True:
        conn, _ = server.accept()
        threading.Thread(target=handle, args=(conn, log_path, log_lock), daemon=True).start()


if __name__ == "__main__":
    sys.exit(main())
