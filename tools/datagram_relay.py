"""Owned UDP relay with actual loss, duplication, reordering and bounded queues."""

import heapq
import math
import random
import select
import socket
import struct
import threading

from testing.relay_clock import relay_time


IPV4_UDP_HEADERS = 20 + 8
IPV4_MTU = 1500
DEFAULT_BURST = 65536
DATAGRAM_HEADER = struct.Struct("!dBH")


class PacketLoss:
    """Draw once at the start of a loss run. Keep the two directions independent."""

    def __init__(self, probability, packets):
        self.probability, self.packets = probability, packets
        self.remaining = [0, 0]

    def drop(self, direction, rng):
        if self.remaining[direction]:
            self.remaining[direction] -= 1
        elif rng.random() < self.probability:
            self.remaining[direction] = self.packets - 1
        else:
            return False
        return True


class DatagramRelay:
    def __init__(self, listen_port, target_port, delay_ms, record_path=None, *, lane=0, lanes=1):
        if not 0 <= lane < lanes:
            raise ValueError("Invalid relay index")
        self.lane, self.lanes = lane, lanes
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.listener.bind(("127.0.0.1", listen_port))
        self.listener.setblocking(False)
        self.target = ("127.0.0.1", target_port)
        self.delay, self.jitter = delay_ms / 1000, 0
        self.loss, self.duplicate = PacketLoss(0, 1), 0
        self.downstream_bytes_per_second = self.upstream_bytes_per_second = 0
        self.ipv4_link = False
        self.stall = (0, 0)
        self.resume_times = []
        self.burst_ends = []
        self.downstream_bytes = self.upstream_bytes = self.connections = 0
        self.dropped = self.duplicates = self.max_packet_bytes = 0
        self.error = None
        self.stop = threading.Event()
        self.record = None
        if record_path:
            record_path.mkdir(parents=True, exist_ok=True)
            self.record = (record_path / "datagrams.bin").open("wb")
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def configure(self, settings, default_delay_ms):
        delay = settings.get("delay_ms", default_delay_ms)
        jitter = settings.get("jitter_ms", 0)
        loss = settings.get("loss_percent", 0)
        packets = settings.get("loss_burst_packets", 1)
        if type(packets) is not int or not 1 <= packets <= 64:
            raise ValueError("Invalid packet burst length")
        duplicate = settings.get("duplicate_percent", 0)
        rates = [settings.get(name + "_bytes_per_second", 0) for name in ("downstream", "upstream")]
        ipv4_link = settings.get("ipv4_link", False)
        if not isinstance(ipv4_link, bool):
            raise ValueError("Invalid IPv4 link setting")
        interval, duration = settings.get("stall_every_ms", 0), settings.get("stall_ms", 0)
        numbers = (delay, jitter, loss, duplicate, interval, duration)
        if any(type(x) not in (int, float) or not math.isfinite(x) or x < 0 for x in numbers):
            raise ValueError("Invalid UDP impairment profile")
        if max(delay, jitter, duration) > 5000 or max(loss, duplicate) > 100:
            raise ValueError("UDP impairment out of range")
        if any(type(rate) is not int or rate < 0 for rate in rates):
            raise ValueError("Invalid UDP bandwidth")
        if bool(interval) != bool(duration) or duration and duration >= interval:
            raise ValueError("Invalid UDP burst-loss interval")
        self.delay, self.jitter = delay / 1000, jitter / 1000
        # The control file may be republished at every stage boundary.
        if (self.loss.probability, self.loss.packets) != (loss / 100, packets):
            self.loss = PacketLoss(loss / 100, packets)
        self.duplicate = duplicate / 100
        self.ipv4_link = ipv4_link
        self.downstream_bytes_per_second, self.upstream_bytes_per_second = rates
        self.stall = (interval / 1000, duration / 1000)

    def settings(self):
        return {
            "transport": "udp",
            "ipv4_link": self.ipv4_link,
            "delay_ms": self.delay * 1000,
            "jitter_ms": self.jitter * 1000,
            "loss_percent": self.loss.probability * 100,
            "loss_burst_packets": self.loss.packets,
            "duplicate_percent": self.duplicate * 100,
            "downstream_bytes_per_second": self.downstream_bytes_per_second,
            "upstream_bytes_per_second": self.upstream_bytes_per_second,
            "stall_every_ms": self.stall[0] * 1000,
            "stall_ms": self.stall[1] * 1000,
            "resume_times": list(self.resume_times),
            "downstream_burst_ends": list(self.burst_ends),
            "dropped_datagrams": self.dropped,
            "duplicated_datagrams": self.duplicates,
            "max_datagram_bytes": self.max_packet_bytes,
        }

    def stall_end(self, began, now):
        # Stagger independent outages without shifting the recording clock.
        interval, duration = self.stall
        origin = began + interval * self.lane / self.lanes
        elapsed = now - origin
        if not interval or elapsed < interval or elapsed % interval >= duration:
            return None
        return origin + math.floor(elapsed / interval) * interval + duration

    def run(self):
        clients, upstream, pending = {}, {}, []
        rng = random.Random(103 + self.lane)
        sequence, queued = 0, 0
        began = credited = relay_time()
        credit = [float(DEFAULT_BURST)] * 2
        try:
            while not self.stop.is_set():
                readable, _, _ = select.select([self.listener, *upstream], [], [], 0.002)
                for source in readable:
                    for _ in range(256):
                        try:
                            data, address = source.recvfrom(65536)
                        except BlockingIOError:
                            break
                        if source is self.listener:
                            if address not in clients:
                                if len(clients) >= 16:
                                    self.dropped += 1
                                    continue
                                sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                                sock.bind(("127.0.0.1", 0))
                                sock.setblocking(False)
                                clients[address], upstream[sock] = sock, address
                                self.connections += 1
                            target, destination, direction = clients[address], self.target, 0
                        else:
                            if address != self.target:
                                continue
                            target, destination, direction = self.listener, upstream[source], 1
                        now = relay_time()
                        self.max_packet_bytes = max(self.max_packet_bytes, len(data))
                        if self.record:
                            # Timestamp, direction, payload length, complete UDP payload.
                            self.record.write(
                                DATAGRAM_HEADER.pack(now, direction, len(data)) + data
                            )
                        end = self.stall_end(began, now)
                        if end is not None and direction == 1:
                            # Record only windows which actually suppressed downstream data.
                            if not self.resume_times or end > self.resume_times[-1]:
                                self.resume_times.append(end)
                        loss = self.loss
                        dropped = end is None and loss.drop(direction, rng)
                        # Keep real packet runs separate from periodic blackouts.
                        # No extra RNG calls, including on the opposite direction.
                        if (
                            dropped
                            and self.record
                            and direction == 1
                            and loss.packets > 1
                            and not loss.remaining[direction]
                        ):
                            self.burst_ends.append(now)
                        if end is not None or dropped or queued + len(data) > 524288:
                            self.dropped += 1
                            continue
                        copies = 2 if rng.random() < self.duplicate else 1
                        self.duplicates += copies - 1
                        for _ in range(copies):
                            due = now + max(0, self.delay + rng.uniform(-self.jitter, self.jitter))
                            sequence += 1
                            heapq.heappush(
                                pending, (due, sequence, target, destination, direction, data)
                            )
                            queued += len(data)
                now = relay_time()
                rates = [self.upstream_bytes_per_second, self.downstream_bytes_per_second]
                # The optional link profile charges IP and UDP headers as well as payloads.
                # One MTU of burst credit prevents idle time from hiding a slow link.
                wire = self.ipv4_link
                burst = IPV4_MTU if wire else DEFAULT_BURST
                for direction, rate in enumerate(rates):
                    credit[direction] = min(burst, credit[direction] + rate * (now - credited))
                credited = now
                deferred = []
                blocked = set()
                while pending and pending[0][0] <= now:
                    packet = heapq.heappop(pending)
                    due, sequence_number, target, destination, direction, data = packet
                    if now - due > 0.5:
                        self.dropped += 1
                        queued -= len(data)
                        continue
                    # Preserve due-order within each bandwidth queue. Letting
                    # later small packets spend its credit can permanently
                    # starve MTU-sized fragments under sustained load.
                    cost = len(data) + (IPV4_UDP_HEADERS if wire else 0)
                    # Charge oversized test packets in full, carrying any debt forward.
                    if direction in blocked or (
                        rates[direction] and credit[direction] < min(cost, burst)
                    ):
                        blocked.add(direction)
                        deferred.append(packet)
                        continue
                    try:
                        target.sendto(data, destination)
                    except BlockingIOError:
                        blocked.add(direction)
                        deferred.append(packet)
                        continue
                    queued -= len(data)
                    if rates[direction]:
                        credit[direction] -= cost
                    if direction:
                        self.downstream_bytes += len(data)
                    else:
                        self.upstream_bytes += len(data)
                for packet in deferred:
                    heapq.heappush(pending, packet)
        except Exception as error:
            self.error = str(error)
        finally:
            for sock in upstream:
                sock.close()
            self.listener.close()
            if self.record:
                self.record.close()

    def close(self):
        self.stop.set()
        self.thread.join(timeout=3)
        if self.thread.is_alive():
            raise RuntimeError("UDP relay did not stop")
