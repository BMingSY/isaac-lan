"""Exercise whole UDP payloads, impairment, route ownership and live recovery."""

import socket
import threading
import time
import unittest

from datagram_relay import DatagramRelay, PacketLoss


class DatagramRelayTest(unittest.TestCase):
    def test_independent_links_stagger_stalls_and_keep_separate_limits(self):
        profile = {"stall_every_ms": 4000, "stall_ms": 250, "downstream_bytes_per_second": 32768}
        first = DatagramRelay(0, 12345, 45, lane=0, lanes=2)
        second = DatagramRelay(0, 12345, 45, lane=1, lanes=2)
        try:
            for link in (first, second):
                link.configure(profile, 45)
            self.assertIsNone(second.stall_end(100, 102))
            self.assertEqual(first.stall_end(100, 104), 104.25)
            self.assertIsNone(second.stall_end(100, 104))
            self.assertIsNone(first.stall_end(100, 104.25))
            self.assertIsNone(first.stall_end(100, 106))
            self.assertEqual(second.stall_end(100, 106.1), 106.25)
            first.configure({}, 0)
            self.assertIsNone(first.stall_end(100, 108))
            self.assertEqual(second.stall_end(100, 110), 110.25)
            self.assertEqual(second.settings()["downstream_bytes_per_second"], 32768)
        finally:
            first.close()
            second.close()

    def test_bandwidth_queue_does_not_starve_full_size_datagrams(self):
        server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        server.bind(("127.0.0.1", 0))
        server.settimeout(1)
        relay = DatagramRelay(0, server.getsockname()[1], 0)
        relay.configure({"downstream_bytes_per_second": 6000}, 0)
        client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        client.setblocking(False)
        try:
            client.sendto(b"route", relay.listener.getsockname())
            _, route = server.recvfrom(65536)
            # Exhaust the initial burst, then keep small traffic above the
            # bandwidth limit while a full-size fragment waits its turn.
            for _ in range(3):
                server.sendto(b"warm" * 5500, route)
            time.sleep(0.1)
            server.sendto(b"L" * 1200, route)
            began, arrived = time.monotonic(), False
            while time.monotonic() - began < 2:
                server.sendto(b"s" * 100, route)
                while True:
                    try:
                        data, _ = client.recvfrom(65536)
                        arrived |= data == b"L" * 1200
                    except BlockingIOError:
                        break
                time.sleep(0.01)
            self.assertTrue(arrived, "Small packets starved a full-size UDP fragment")
            self.assertIsNone(relay.error)
        finally:
            relay.close()
            client.close()
            server.close()

    def test_ipv4_link_charges_headers_and_limits_initial_burst(self):
        with (
            socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as server,
            socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client,
        ):
            server.bind(("127.0.0.1", 0))
            server.settimeout(1)
            relay = DatagramRelay(0, server.getsockname()[1], 0)
            try:
                relay.configure({"ipv4_link": True, "upstream_bytes_per_second": 160}, 0)
                # Both payloads fit the initial 1500 bytes. With IPv4/UDP headers the
                # second packet must wait for 36 bytes at 160 bytes/s, or 225 ms.
                packets = [b"A" * 740, b"B" * 740]
                start = time.monotonic()
                for packet in packets:
                    client.sendto(packet, relay.listener.getsockname())
                for packet in packets:
                    self.assertEqual(server.recvfrom(65536)[0], packet)
                self.assertGreaterEqual(time.monotonic() - start, 0.20)
            finally:
                # The receiver can wake up before sendto returns in the relay thread.
                relay.close()
            self.assertIsNone(relay.error)
            self.assertEqual(relay.upstream_bytes, sum(map(len, packets)))
            self.assertEqual(relay.dropped, 0)

    def test_loss_reordering_duplication_and_recovery(self):
        server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        server.bind(("127.0.0.1", 0))
        server.settimeout(0.05)
        stop = threading.Event()

        def echo():
            while not stop.is_set():
                try:
                    data, address = server.recvfrom(65536)
                    server.sendto(data, address)
                except TimeoutError:
                    continue

        worker = threading.Thread(target=echo)
        worker.start()
        relay = DatagramRelay(0, server.getsockname()[1], 5)
        client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        client.settimeout(0.1)
        destination = relay.listener.getsockname()
        try:
            relay.configure({"loss_percent": 100}, 5)
            client.sendto(b"discard", destination)
            with self.assertRaises(TimeoutError):
                client.recvfrom(65536)
            relay.configure({"loss_percent": 20, "duplicate_percent": 50, "jitter_ms": 20}, 5)
            for number in range(100):
                client.sendto(number.to_bytes(2, "big") + b"payload" * 100, destination)
            received = []
            deadline = time.monotonic() + 0.6
            while time.monotonic() < deadline:
                try:
                    data, _ = client.recvfrom(65536)
                    self.assertEqual(data[2:], b"payload" * 100)
                    received.append(int.from_bytes(data[:2], "big"))
                except TimeoutError:
                    continue
            self.assertGreater(len(received), 20)
            self.assertLess(len(set(received)), len(received))
            self.assertNotEqual(received, sorted(received))
            self.assertGreater(relay.dropped, 10)
            self.assertGreater(relay.duplicates, 10)
            relay.configure({}, 0)
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as other:
                other.settimeout(1)
                other.sendto(b"second route", destination)
                self.assertEqual(other.recvfrom(65536)[0], b"second route")
            self.assertEqual(relay.connections, 2)
            self.assertIsNone(relay.error)
        finally:
            client.close()
            relay.close()
            stop.set()
            worker.join(timeout=2)
            server.close()

    def test_loss_runs_stop_at_the_configured_count_and_do_not_cross_directions(self):
        from unittest.mock import Mock

        loss = PacketLoss(0.05, 3)
        rng = Mock()
        rng.random.side_effect = [0.01, 0.5, 0.8]
        self.assertTrue(loss.drop(1, rng))
        self.assertFalse(loss.drop(0, rng))
        self.assertTrue(loss.drop(1, rng))
        self.assertTrue(loss.drop(1, rng))
        self.assertFalse(loss.drop(1, rng))

    def test_invalid_profile_does_not_partially_apply(self):
        relay = DatagramRelay(0, 1, 10)
        try:
            before = relay.settings()
            for profile in (
                {"loss_percent": 101},
                {"loss_burst_packets": False},
                {"loss_burst_packets": 0},
                {"loss_burst_packets": 65},
                {"jitter_ms": float("nan")},
                {"upstream_bytes_per_second": -1},
                {"stall_ms": 100},
                {"ipv4_link": "yes"},
            ):
                with self.assertRaises(ValueError):
                    relay.configure(profile, 20)
                self.assertEqual(relay.settings(), before)
        finally:
            relay.close()
