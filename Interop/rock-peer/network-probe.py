#!/usr/bin/env python3
"""Independent TCP throughput reference; discards bytes and exits after one bounded run."""
import argparse
import concurrent.futures
import json
import socket
import time

p = argparse.ArgumentParser()
p.add_argument('--listen', action='store_true')
p.add_argument('--host', default='192.168.1.94')
p.add_argument('--port', type=int, default=27500)
p.add_argument('--streams', type=int, default=4)
p.add_argument('--seconds', type=float, default=15)
a = p.parse_args()
if a.listen:
    with socket.socket() as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(('0.0.0.0', a.port))
        listener.listen(a.streams)
        listener.settimeout(30)
        print('READY', flush=True)
        def receive(connection):
            with connection:
                connection.settimeout(a.seconds + 10)
                total = 0
                started = time.monotonic()
                while data := connection.recv(256 * 1024):
                    total += len(data)
                return {'bytes': total, 'seconds': time.monotonic() - started}
        with concurrent.futures.ThreadPoolExecutor(max_workers=a.streams) as pool:
            futures = [pool.submit(receive, listener.accept()[0]) for _ in range(a.streams)]
            results = [f.result() for f in futures]
        print(json.dumps({'streams': results, 'Mbps': sum(x['bytes'] for x in results) * 8 / max(x['seconds'] for x in results) / 1e6}), flush=True)
else:
    def send(_):
        with socket.create_connection((a.host, a.port), timeout=30) as connection:
            connection.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 256 * 1024)
            block = bytes(64 * 1024)
            end = time.monotonic() + a.seconds
            total = 0
            while time.monotonic() < end:
                connection.sendall(block)
                total += len(block)
            connection.shutdown(socket.SHUT_WR)
            return total
    with concurrent.futures.ThreadPoolExecutor(max_workers=a.streams) as pool:
        print(json.dumps({'sentBytes': sum(pool.map(send, range(a.streams)))}))
