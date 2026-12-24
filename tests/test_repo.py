import ast
import json
import os
import re
import subprocess
import tempfile
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MIHOMO_NETWORK_SH = os.path.join(REPO_ROOT, "mihomo_network.sh")


SAMPLE_CONFIG = """# Mihomo 代理服务端配置
mode: rule
log-level: warning
allow-lan: true
bind-address: "*"

listeners:
  - name: "vless-reality-in-443"
    type: vless
    port: 443

rules:
  - MATCH,DIRECT
"""


def run_network_engine(args):
    """Run the embedded network_engine function from mihomo_network.sh."""
    script = f"""
source <(sed '/^main "\\$@"$/d' {json.dumps(MIHOMO_NETWORK_SH)})
network_engine "$@"
"""
    return subprocess.run(
        ["bash", "-c", script, "_", *args],
        capture_output=True,
        text=True,
    )


class TestRepoHygiene(unittest.TestCase):
    def test_all_shell_scripts_pass_bash_n(self):
        sh_files = sorted(f for f in os.listdir(REPO_ROOT) if f.endswith(".sh"))
        self.assertGreater(len(sh_files), 0)
        for fname in sh_files:
            res = subprocess.run(
                ["bash", "-n", os.path.join(REPO_ROOT, fname)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, f"{fname} failed bash -n: {res.stderr}")

    def test_embedded_python_heredocs_parse_cleanly(self):
        sh_files = sorted(f for f in os.listdir(REPO_ROOT) if f.endswith(".sh"))
        for fname in sh_files:
            with open(os.path.join(REPO_ROOT, fname), encoding="utf-8") as fh:
                text = fh.read()
            blocks = re.findall(r"python3[^\n]*<<\s*'?([A-Z_]+)'?\n(.*?)\n\1\b", text, re.S)
            for idx, (_, code) in enumerate(blocks):
                try:
                    ast.parse(code)
                except SyntaxError as exc:
                    self.fail(f"{fname} embedded python block #{idx + 1} syntax error: {exc}")

    def test_no_stale_upstream_or_removed_snell_refs(self):
        for fname in sorted(os.listdir(REPO_ROOT)):
            path = os.path.join(REPO_ROOT, fname)
            if not os.path.isfile(path) or not (fname.endswith(".sh") or fname.endswith(".md")):
                continue
            with open(path, encoding="utf-8") as fh:
                text = fh.read()
            self.assertNotIn("D3-3109", text, f"Stale upstream owner found in {fname}")
            self.assertNotIn("install_snell", text, f"Removed Snell reference found in {fname}")


class TestMihomoNetworkEngine(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.cfg = os.path.join(self.tmpdir.name, "config.yaml")
        with open(self.cfg, "w", encoding="utf-8") as f:
            f.write(SAMPLE_CONFIG)

    def tearDown(self):
        self.tmpdir.cleanup()

    def read_cfg(self):
        with open(self.cfg, "r", encoding="utf-8") as f:
            return f.read()

    def test_ipv6_toggle_and_idempotency(self):
        res = run_network_engine(["ipv6", self.cfg, "off"])
        self.assertEqual(res.returncode, 0, res.stderr)
        content = self.read_cfg()
        self.assertIn("ipv6: false\n", content)
        self.assertIn('name: "vless-reality-in-443"', content)
        self.assertIn("- MATCH,DIRECT", content)

        # Toggle on
        res = run_network_engine(["ipv6", self.cfg, "on"])
        self.assertEqual(res.returncode, 0, res.stderr)
        content = self.read_cfg()
        self.assertIn("ipv6: true\n", content)
        self.assertNotIn("ipv6: false", content)
        self.assertEqual(content.count("ipv6:"), 1)

    def test_dns_preset_respects_ipv6_and_syncs_on_toggle(self):
        # Turn IPv6 off first, then apply DoH preset
        self.assertEqual(run_network_engine(["ipv6", self.cfg, "off"]).returncode, 0)
        res = run_network_engine(["dns-preset", self.cfg, "cf-google-doh"])
        self.assertEqual(res.returncode, 0, res.stderr)

        st = run_network_engine(["status", self.cfg])
        self.assertEqual(st.returncode, 0, st.stderr)
        data = json.loads(st.stdout)
        self.assertFalse(data["ipv6"])
        self.assertTrue(data["dns"]["enable"])
        self.assertFalse(data["dns"]["ipv6"])
        self.assertEqual(data["dns"]["default_nameserver"], ["1.1.1.1", "8.8.8.8"])
        self.assertEqual(
            data["dns"]["nameserver"],
            ["https://cloudflare-dns.com/dns-query", "https://dns.google/dns-query"],
        )

        # Toggle IPv6 back on -> dns.ipv6 must also sync to true
        self.assertEqual(run_network_engine(["ipv6", self.cfg, "on"]).returncode, 0)
        data2 = json.loads(run_network_engine(["status", self.cfg]).stdout)
        self.assertTrue(data2["ipv6"])
        self.assertTrue(data2["dns"]["ipv6"])

    def test_custom_dns_auto_bootstrap_and_disable(self):
        res = run_network_engine(["dns-set", self.cfg, "https://dns.quad9.net/dns-query,1.1.1.1", ""])
        self.assertEqual(res.returncode, 0, res.stderr)
        data = json.loads(run_network_engine(["status", self.cfg]).stdout)
        self.assertEqual(data["dns"]["default_nameserver"], ["1.1.1.1", "8.8.8.8"])
        self.assertEqual(data["dns"]["nameserver"], ["https://dns.quad9.net/dns-query", "1.1.1.1"])

        # Turn off custom DNS
        res = run_network_engine(["dns-off", self.cfg])
        self.assertEqual(res.returncode, 0, res.stderr)
        data = json.loads(run_network_engine(["status", self.cfg]).stdout)
        self.assertIsNone(data["dns"])
        # Ensure listeners & rules survived
        content = self.read_cfg()
        self.assertIn("listeners:", content)
        self.assertIn("- MATCH,DIRECT", content)

    def test_invalid_dns_rejected(self):
        res = run_network_engine(["dns-set", self.cfg, "not a valid dns", ""])
        self.assertNotEqual(res.returncode, 0)
        res2 = run_network_engine(["dns-set", self.cfg, "1.1.1.1", "not-an-ip"])
        self.assertNotEqual(res2.returncode, 0)


if __name__ == "__main__":
    unittest.main()
