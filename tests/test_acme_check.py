"""Offline regression tests: an ACME transfer failure must not be parsed as JSON."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class AcmeCheckTests(unittest.TestCase):
    def run_check(self, response='', status=0):
        with tempfile.TemporaryDirectory(prefix='acme-curl-test-') as directory:
            curl = Path(directory) / 'curl'
            curl.write_text(
                '#!/bin/sh\n'
                'if [ "$ACME_TEST_STATUS" != 0 ]; then\n'
                '  printf "curl: (%s) simulated transfer failure\\n" "$ACME_TEST_STATUS" >&2\n'
                '  exit "$ACME_TEST_STATUS"\n'
                'fi\n'
                'printf "%s" "$ACME_TEST_RESPONSE"\n'
            )
            curl.chmod(0o700)
            env = dict(os.environ, PATH=directory + os.pathsep + os.environ['PATH'],
                       ACME_TEST_STATUS=str(status), ACME_TEST_RESPONSE=response)
            return subprocess.run(['bash', str(ROOT / 'scripts/check-acme.sh')],
                                  env=env, capture_output=True, text=True)

    def test_timeout_retains_curl_status_without_json_traceback(self):
        result = self.run_check(status=28)
        self.assertEqual(result.returncode, 28)
        self.assertIn('出站 HTTPS 请求失败', result.stderr)
        self.assertNotIn('Traceback', result.stderr)
        self.assertNotIn('JSONDecodeError', result.stderr)
        self.assertNotIn('检查通过', result.stdout)

    def test_http_transfer_failure_is_not_parsed(self):
        result = self.run_check(status=22)
        self.assertEqual(result.returncode, 22)
        self.assertNotIn('Traceback', result.stderr)

    def test_non_json_response_has_clear_error(self):
        result = self.run_check('<html>upstream error</html>')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('不是有效 JSON', result.stderr)
        self.assertNotIn('Traceback', result.stderr)

    def test_missing_profile_fails(self):
        result = self.run_check(json.dumps({'meta': {'profiles': {}}}))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('未公布 shortlived', result.stderr)

    def test_shortlived_profile_passes(self):
        result = self.run_check(json.dumps({'meta': {'profiles': {'shortlived': 'profile-url'}}}))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('检查通过', result.stdout)


if __name__ == '__main__':
    unittest.main()
