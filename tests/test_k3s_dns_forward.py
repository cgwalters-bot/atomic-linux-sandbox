"""Offline tests for the per-link CoreDNS forward renderer; no resolved or k3s."""

import importlib.machinery
import importlib.util
from pathlib import Path
import sys
import unittest


# The script lives in custom/system/, which is copied into the image.
sys.dont_write_bytecode = True
SCRIPT = Path(__file__).resolve().parents[1] / "custom/system/usr/libexec/atomic-linux/k3s-dns-forward"
loader = importlib.machinery.SourceFileLoader("k3s_dns_forward", str(SCRIPT))
spec = importlib.util.spec_from_loader(loader.name, loader)
forward = importlib.util.module_from_spec(spec)
loader.exec_module(forward)

DNS = """\
Global: 1.1.1.1
Link 2 (eth0): 192.168.1.1
Link 5 (tun0): 10.8.0.1 [fd00::53]:5353 10.8.0.2:53%5#dns.corp.example
Link 6 (wg0): 10.9.0.1 10.8.0.1
Link 7 (lo1): 127.0.0.53 fe80::1%7
"""

DOMAIN = """\
Global: ~.
Link 2 (eth0): home.arpa
Link 5 (tun0): ~corp.example ~. ~svc.cluster.local
Link 6 (wg0): Corp.Example. lab.test
Link 7 (lo1): ~unreachable.test
Link 8 (eth1): ~noservers.test
"""


class Forwards(unittest.TestCase):
    def test_routes(self):
        self.assertEqual(forward.forwards(DNS, DOMAIN), {
            "home.arpa": ["192.168.1.1:53"],
            "corp.example": ["10.8.0.1:53", "[fd00::53]:5353", "10.8.0.2:53", "10.9.0.1:53"],
            "lab.test": ["10.9.0.1:53", "10.8.0.1:53"],
        })

    def test_rejects_corefile_injection(self):
        for word in ["corp.example{", "a}b.test", "x\nforward", "lab.test\n", "-bad.test", "a..b",
                     "under_score.test", "a" * 64 + ".test", "cluster.local", "svc.cluster.local", "local",
                     "arpa", "10.in-addr.arpa", "42.10.in-addr.arpa", "1.43.10.in-addr.arpa", "."]:
            with self.subTest(word=word):
                self.assertIsNone(forward.domain(word))
        for word in ["10.0.0.1:0", "10.0.0.1:65536", "[::1]x", "10.0.0.1:53{",
                     "host.example", "0.0.0.0", "169.254.1.1", "::1"]:
            with self.subTest(word=word):
                self.assertIsNone(forward.server(word))

    def test_manifest(self):
        text = forward.manifest({"corp.example": ["10.8.0.1:53", "[fd00::53]:5353"]})
        self.assertIn("  name: coredns-custom\n  namespace: kube-system\n", text)
        self.assertIn(
            "  atomic-linux-corp.example.server: |\n"
            "    corp.example:53 {\n"
            "        errors\n"
            "        cache 30\n"
            "        forward . 10.8.0.1:53 [fd00::53]:5353\n"
            "    }\n", text)
        # Disabling empties the ConfigMap, since k3s keeps a deleted manifest's objects.
        self.assertTrue(forward.manifest({}).endswith("data: {}\n"))

    def test_keeps_unrelated_zones(self):
        for word in ["home.arpa", "168.192.in-addr.arpa", "local.example", "cluster.localdomain"]:
            with self.subTest(word=word):
                self.assertEqual(forward.domain(word), word)


if __name__ == "__main__":
    unittest.main()
