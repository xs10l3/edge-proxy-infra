"""Offline regression tests for bounded, verified ACME directory requests."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
VALID_DIRECTORY = json.dumps({'meta': {'profiles': {'shortlived': 'profile-url'}}})


class AcmeCheckTests(unittest.TestCase):
    def run_check(self, response='', status=0, sequence=None):
        with tempfile.TemporaryDirectory(prefix='acme-curl-test-') as directory:
            base = Path(directory)
            curl = base / 'curl'
            curl.write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
counter = Path(os.environ['ACME_TEST_COUNTER'])
n = int(counter.read_text()) if counter.exists() else 0
counter.write_text(str(n + 1))
with open(os.environ['ACME_TEST_CALLS'], 'a') as f:
    f.write(json.dumps(sys.argv[1:]) + '\\n')
sequence = json.loads(os.environ['ACME_TEST_SEQUENCE'])
result = sequence[min(n, len(sequence) - 1)]
sys.stdout.write(result.get('response', ''))
if result['status']:
    sys.stderr.write('curl: (%s) simulated transfer failure\\n' % result['status'])
sys.exit(result['status'])
''')
            curl.chmod(0o700)
            # Retries run without real networking or delays.
            sleep = base / 'sleep'
            sleep.write_text('#!/bin/sh\nexit 0\n')
            sleep.chmod(0o700)
            calls_file = base / 'calls.jsonl'
            env = dict(os.environ, PATH=directory + os.pathsep + os.environ['PATH'],
                       ACME_TEST_COUNTER=str(base / 'counter'), ACME_TEST_CALLS=str(calls_file),
                       ACME_TEST_SEQUENCE=json.dumps(sequence or [{'response': response, 'status': status}]))
            result = subprocess.run(['bash', str(ROOT / 'scripts/check-acme.sh')],
                                    env=env, capture_output=True, text=True)
            calls = [json.loads(line) for line in calls_file.read_text().splitlines()]
            return result, calls

    def test_timeout_stops_after_three_attempts_with_original_status(self):
        result, calls = self.run_check(status=28)
        self.assertEqual(result.returncode, 28)
        self.assertEqual(len(calls), 3)
        self.assertIn('第 3/3 次', result.stderr)
        self.assertIn('停止迁移', result.stderr)
        self.assertNotIn('Traceback', result.stderr)
        self.assertNotIn('JSONDecodeError', result.stderr)
        self.assertNotIn('检查通过', result.stdout)

    def test_timeout_then_success_validates_profile(self):
        result, calls = self.run_check(sequence=[
            {'status': 28}, {'status': 0, 'response': VALID_DIRECTORY}])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 2)
        self.assertIn('检查通过', result.stdout)
        self.assertIn('间歇性故障', result.stderr)

    def test_failed_partial_body_does_not_corrupt_retry_json(self):
        result, calls = self.run_check(sequence=[
            {'status': 18, 'response': '{"partial":'},
            {'status': 0, 'response': VALID_DIRECTORY}])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 2)

    def test_http_error_is_not_retried_or_parsed(self):
        result, calls = self.run_check(status=22)
        self.assertEqual(result.returncode, 22)
        self.assertEqual(len(calls), 1)
        self.assertNotIn('Traceback', result.stderr)

    def test_certificate_error_is_not_retried(self):
        result, calls = self.run_check(status=60)
        self.assertEqual(result.returncode, 60)
        self.assertEqual(len(calls), 1)

    def test_non_json_response_is_not_retried(self):
        result, calls = self.run_check('<html>upstream error</html>')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(calls), 1)
        self.assertIn('不是有效 JSON', result.stderr)
        self.assertNotIn('Traceback', result.stderr)

    def test_missing_profile_is_not_retried(self):
        result, calls = self.run_check(json.dumps({'meta': {'profiles': {}}}))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(calls), 1)
        self.assertIn('未公布 shortlived', result.stderr)

    def test_success_uses_ipv4_without_weakening_certificate_checks(self):
        result, calls = self.run_check(VALID_DIRECTORY)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 1)
        args = calls[0]
        self.assertIn('--ipv4', args)
        self.assertNotIn('--insecure', args)
        self.assertNotIn('-k', args)
        self.assertNotIn('--resolve', args)
        self.assertIn('检查通过', result.stdout)


if __name__ == '__main__':
    unittest.main()
