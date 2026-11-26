"""Exercise the real verification blocks without Docker or networking."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = (ROOT / 'scripts/migrate.sh').read_text()


class VerifyTests(unittest.TestCase):
    def check(self, block, response, status):
        with tempfile.TemporaryDirectory(prefix='verify-test-') as directory:
            curl = Path(directory) / 'curl'
            curl.write_text('#!/bin/sh\nprintf "%s" "$VERIFY_TEST_RESPONSE"\nexit "$VERIFY_TEST_STATUS"\n')
            curl.chmod(0o700)
            harness = '''set -Eeuo pipefail
TASK_PUBLIC_IP=113.44.1.240
die() { printf '%s\\n' "$*" >&2; exit 1; }
sleep() { :; }
edge_compose() { printf 'diagnostic logs captured\\n' >&2; }
trap 'printf "unexpected ERR trap\\n" >&2' ERR
'''
            env = dict(os.environ, PATH=directory + os.pathsep + os.environ['PATH'],
                       VERIFY_TEST_RESPONSE=response, VERIFY_TEST_STATUS=str(status))
            result = subprocess.run(['bash', '-c', harness + block], env=env,
                                    capture_output=True, text=True)
            self.assertNotIn('unexpected ERR trap', result.stderr)
            self.assertNotIn('unbound variable', result.stderr)
            return result

    def test_health_requires_200_and_ok(self):
        block = SCRIPT[SCRIPT.index('    if TASK_HTTP_HEALTH='):SCRIPT.index('    # Preserve the IP URL')]
        self.assertEqual(self.check(block, 'ok\n200', 0).returncode, 0)
        self.assertNotEqual(self.check(block, '\n308', 0).returncode, 0)

    def test_valid_tls_503_is_expected(self):
        block = SCRIPT[SCRIPT.index('    TASK_TLS_READY=false'):SCRIPT.index("    printf '本机 HTTPS 信任链")]
        self.assertEqual(self.check(block, '503', 0).returncode, 0)

    def test_tls_failure_reports_logs_without_duplicate_traps(self):
        block = SCRIPT[SCRIPT.index('    TASK_TLS_READY=false'):SCRIPT.index("    printf '本机 HTTPS 信任链")]
        result = self.check(block, '000', 35)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stderr.count('本机 HTTPS 检查第'), 3)
        self.assertIn('diagnostic logs captured', result.stderr)
        self.assertIn('服务保持运行', result.stderr)

    def test_untrusted_certificate_stops_without_repeated_attempts(self):
        block = SCRIPT[SCRIPT.index('    TASK_TLS_READY=false'):SCRIPT.index("    printf '本机 HTTPS 信任链")]
        result = self.check(block, '000', 60)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stderr.count('本机 HTTPS 检查第'), 1)


if __name__ == '__main__':
    unittest.main()
