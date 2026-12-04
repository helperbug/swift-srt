"""Bounded userspace UDP impairment. Only this test's sockets are affected."""
import heapq
import random
import select
import socket
import threading
import time

class Proxy:
    def __init__(self, port, target, *, loss=0, delay=0, jitter=0, mbps=0, seed=42):
        self.socket = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.socket.bind(("0.0.0.0", port))
        self.socket.setblocking(False)
        self.target = target
        self.client = None
        self.loss, self.delay, self.jitter, self.mbps = loss, delay / 1000, jitter / 1000, mbps
        self.random = random.Random(seed)
        self.stop = threading.Event()
        self.stats = {"forwarded": 0, "dropped": 0, "peakQueuedBytes": 0}
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        pending, serial, queued = [], 0, 0
        available = [0., 0.]
        while not self.stop.is_set():
            now = time.monotonic()
            while pending and pending[0][0] <= now:
                _, _, data, destination = heapq.heappop(pending)
                queued -= len(data)
                self.socket.sendto(data, destination)
                self.stats["forwarded"] += 1
            wait = min(.02, max(0, pending[0][0] - now)) if pending else .02
            if not select.select([self.socket], [], [], wait)[0]:
                continue
            data, origin = self.socket.recvfrom(65536)
            direction = 1 if origin == self.target else 0
            if direction == 0:
                if self.client is None:
                    self.client = origin
                if origin != self.client:
                    continue
            destination = self.client if direction else self.target
            if destination is None:
                continue
            if self.random.random() < self.loss or len(pending) >= 4096 or queued + len(data) > 8 * 1024 * 1024:
                self.stats["dropped"] += 1
                continue
            now = time.monotonic()
            if self.mbps:
                available[direction] = max(now, available[direction]) + len(data) * 8 / (self.mbps * 1_000_000)
            else:
                available[direction] = now
            due = available[direction] + self.delay + self.random.random() * self.jitter
            heapq.heappush(pending, (due, serial, data, destination))
            serial += 1
            queued += len(data)
            self.stats["peakQueuedBytes"] = max(self.stats["peakQueuedBytes"], queued)

    def close(self):
        self.stop.set()
        self.thread.join(timeout=2)
        self.socket.close()
