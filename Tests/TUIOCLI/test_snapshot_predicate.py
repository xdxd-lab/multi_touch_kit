#!/usr/bin/env python3
"""Synthetic regression cases for empty-alive snapshot detection."""
import unittest

from test_release_server import has_repeated_idle_snapshots, is_idle_periodic_snapshot


def packet(at, fseq, *, source="MultiTouchKit@host", alive=(), sets=()):
    return {"at": at, "fseq": fseq, "source": source, "alive": list(alive), "sets": list(sets)}


class SnapshotPredicateTests(unittest.TestCase):
    def test_dropped_active_burst_release_does_not_qualify(self):
        packets = [
            packet(0.50, 100),
            # Active packets fseq 101...115 were lost; this is an ordinary release.
            packet(0.92, 116),
            packet(1.00, 117),
        ]
        self.assertFalse(is_idle_periodic_snapshot(packets, 1))
        self.assertTrue(is_idle_periodic_snapshot(packets, 2))

    def test_delayed_first_receive_does_not_hide_real_snapshot(self):
        packets = [
            # Receiver starts processing after the process has already been up 0.2 s.
            packet(0.20, 200, alive=[42], sets=[[42]]),
            packet(0.92, 201),
            packet(1.00, 202),
            packet(1.20, 203, alive=[43], sets=[[43]]),
        ]
        self.assertTrue(is_idle_periodic_snapshot(packets, 2))

    def test_repeated_snapshot_search_tolerates_one_missing_packet(self):
        packets = [
            packet(0.92, 10), packet(1.00, 11),
            packet(1.20, 12, alive=[1], sets=[[1]]),
            packet(4.92, 30), packet(5.00, 31),
            packet(5.20, 32, alive=[2], sets=[[2]]),
        ]
        self.assertTrue(has_repeated_idle_snapshots(packets))

    def test_source_or_fseq_discontinuity_rejects_empty_bundle(self):
        packets = [packet(0.92, 10), packet(1.00, 12)]
        self.assertFalse(is_idle_periodic_snapshot(packets, 1))
        packets[1]["fseq"] = 11
        packets[1]["source"] = "different-source"
        self.assertFalse(is_idle_periodic_snapshot(packets, 1))


if __name__ == "__main__":
    unittest.main()
