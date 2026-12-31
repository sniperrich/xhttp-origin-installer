import errno
import json
import os
import pty
import select
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "install-xhttp-origin.sh"
ENV = {**os.environ, "LC_ALL": "C", "PYTHONDONTWRITEBYTECODE": "1"}


def run(args, **kwargs):
    return subprocess.run(
        list(map(str, args)), text=True, capture_output=True, env=ENV, timeout=10, **kwargs
    )


def run_pty(text, *, pipe=False):
    pid, fd = pty.fork()
    if pid == 0:
        args = ["bash", str(SCRIPT)]
        if pipe:
            args = ["bash", "-c", 'cat "$1" | bash', "_", str(SCRIPT)]
        os.execvpe("bash", args, ENV)

    result = bytearray()
    result_status = None
    try:
        os.write(fd, text.encode())
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if not select.select([fd], [], [], 0.2)[0]:
                continue
            try:
                chunk = os.read(fd, 4096)
            except OSError as exc:
                if exc.errno != errno.EIO:
                    raise
                break
            if not chunk:
                break
            result.extend(chunk)
        else:
            raise TimeoutError(result.decode(errors="replace"))
        _, result_status = os.waitpid(pid, 0)
        return os.waitstatus_to_exitcode(result_status), result.decode(errors="replace")
    finally:
        os.close(fd)
        if result_status is None:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            os.waitpid(pid, 0)


class InstallerTests(unittest.TestCase):
    def test_syntax_and_help(self):
        self.assertEqual(run(["bash", "-n", SCRIPT]).returncode, 0)
        help_result = run(["bash", SCRIPT, "--help"])
        self.assertEqual(help_result.returncode, 0)
        self.assertIn("Ubuntu 22.04/24.04/26.04", help_result.stdout)
        self.assertIn("--show-link", help_result.stdout)

    def test_cli_plan_and_validation(self):
        result = run(["bash", SCRIPT, "--plan", "EDGE.EXAMPLE.COM", "--origin-domain", "backend.example.com"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("入口：edge.example.com", result.stdout)
        self.assertIn("源站：backend.example.com", result.stdout)
        self.assertNotEqual(run(["bash", SCRIPT, "--plan", "192.0.2.4"]).returncode, 0)
        self.assertNotEqual(run(["bash", SCRIPT, "--plan", "edge.example.com/abc"]).returncode, 0)
        self.assertNotEqual(run(["bash", SCRIPT, "edge.example.com", "--plan", "--version", "main"]).returncode, 0)
        self.assertNotEqual(run(["bash", SCRIPT, "edge.example.com", "--plan", "--origin-domain", "edge.example.com"]).returncode, 0)

    def test_interactive_even_when_script_is_piped(self):
        code, output = run_pty("4\nedge.example.com\n\n\n\n", pipe=True)
        self.assertEqual(code, 0, output)
        self.assertIn("源站：origin.edge.example.com", output)
        self.assertIn("仅预览", output)

    def test_interactive_declines_before_system_changes(self):
        code, output = run_pty("1\nedge.example.com\nbackend.example.com\n\n\nn\n")
        self.assertEqual(code, 0, output)
        self.assertIn("源站：backend.example.com", output)
        self.assertIn("本机未修改", output)
        self.assertNotIn("[1/4]", output)

    def test_backends(self):
        samples = (
            ("debian", "12", "apt"), ("debian", "13", "apt"),
            ("ubuntu", "22.04", "apt"), ("ubuntu", "24.04", "apt"), ("ubuntu", "26.04", "apt"),
            ("fedora", "44", "dnf"), ("rocky", "10.2", "dnf"),
            ("almalinux", "9.7", "dnf"), ("rhel", "9.8", "dnf"), ("centos", "10", "dnf"),
            ("alpine", "3.23", ""), ("debian", "11", ""), ("ubuntu", "20.04", ""),
        )
        for system, version, expected in samples:
            with self.subTest(system=system, version=version):
                result = run(["bash", "-c", 'source "$1"; backend_for "$2" "$3"', "_", SCRIPT, system, version])
                if expected:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), expected)
                else:
                    self.assertNotEqual(result.returncode, 0)

    def test_package_commands_only_receive_missing_packages(self):
        cmd = (
            'source "$1"; '
            'apt-get() { printf "apt %s\\n" "$*"; }; '
            'dnf() { printf "dnf %s\\n" "$*"; }; '
            'fetch_dependencies apt unzip; fetch_dependencies dnf iproute gzip'
        )
        result = run(["bash", "-c", cmd, "_", SCRIPT])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            "apt update", "apt install -y --no-install-recommends --no-upgrade unzip", "dnf install -y iproute gzip"
        ])

    def test_latest_uses_only_a_valid_official_redirect(self):
        code = 'source "$1"; redirect=$2; fetch() { printf "%s" "$redirect"; }; xray_release latest'
        result = run(["bash", "-c", code, "_", SCRIPT,
                      "https://github.com/XTLS/Xray-core/releases/tag/v26.12.31"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "v26.12.31")
        self.assertNotEqual(run(["bash", "-c", code, "_", SCRIPT,
                                 "https://github.com/another/project/releases/tag/v26.12.31"]).returncode, 0)

    def test_units_rendering_and_reusing_credentials(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            first, second = root / "first", root / "second"
            first.mkdir()
            second.mkdir()
            result = run(["bash", "-c", '''
                source "$1"
                render "$2" edge.example.com origin.edge.example.com "" v26.12.31 v2.11.9
                render "$3" edge.example.com new-origin.example.com "$2/xray-client.json" v26.12.31 v2.11.9
                write_units "$2"
            ''', "_", SCRIPT, first, second])
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((first / "vless-uri.txt").read_text(), (second / "vless-uri.txt").read_text())
            self.assertEqual((first / "xray-client.json").read_text(), (second / "xray-client.json").read_text())
            manifest = json.loads((second / "deployment.json").read_text())
            self.assertEqual(manifest["caddy_version"], "v2.11.9")
            self.assertEqual(manifest["origin_domain"], "new-origin.example.com")
            xray = (first / "xhttp-origin.service").read_text()
            caddy = (first / "xhttp-origin-caddy.service").read_text()
            self.assertIn("LoadCredential=server.json:/etc/xhttp-origin/server.json", xray)
            self.assertIn("DynamicUser=yes", xray)
            self.assertIn("StateDirectory=xhttp-origin-caddy", caddy)
            self.assertIn("CAP_NET_BIND_SERVICE", caddy)
            self.assertIn("admin off", (first / "Caddyfile").read_text())

    def test_legacy_manifest_still_recognized(self):
        with tempfile.TemporaryDirectory() as d:
            manifest = Path(d) / "deployment.json"
            manifest.write_text(json.dumps({
                "edge_domain": "edge.example.com", "origin_domain": "origin.edge.example.com",
                "version": "v26.11.9",
            }))
            result = run(["bash", "-c", 'source "$1"; read_deployment "$2"', "_", SCRIPT, manifest])
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "edge.example.com origin.edge.example.com v26.11.9 legacy")


if __name__ == "__main__":
    unittest.main()
