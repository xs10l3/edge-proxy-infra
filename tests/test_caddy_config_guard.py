"""Offline guard checks for the IP certificate policy after ALPN fallback."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


def configuration():
    return {
        'admin': {'listen': '127.0.0.1:2019'},
        'apps': {
            'http': {'servers': {
                'http': {'listen': [':80']},
                'https': {'listen': [':443'], 'tls_connection_policies': [
                    {'default_sni': '113.44.1.240'}]},
            }},
            'tls': {'automation': {'policies': [{
                'subjects': ['113.44.1.240'],
                'issuers': [{'module': 'acme',
                             'ca': 'https://acme-v02.api.letsencrypt.org/directory',
                             'profile': 'shortlived'}],
            }]}},
        },
    }


class CaddyGuardTests(unittest.TestCase):
    def check(self, config):
        with tempfile.TemporaryDirectory(prefix='caddy-guard-test-') as directory:
            path = Path(directory) / 'caddy.json'
            path.write_text(json.dumps(config))
            return subprocess.run(['python3', str(ROOT / 'scripts/check-config.py'),
                                   'caddy', str(path)], capture_output=True, text=True)

    def test_both_default_challenges_are_accepted(self):
        result = self.check(configuration())
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_http_fallback_cannot_be_disabled(self):
        config = configuration()
        config['apps']['tls']['automation']['policies'][0]['issuers'][0]['challenges'] = {
            'http': {'disabled': True}}
        result = self.check(config)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('HTTP-01', result.stderr)

    def test_tls_alpn_cannot_be_disabled(self):
        config = configuration()
        config['apps']['tls']['automation']['policies'][0]['issuers'][0]['challenges'] = {
            'tls-alpn': {'disabled': True}}
        result = self.check(config)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('TLS-ALPN-01', result.stderr)

    def test_classroom_upstream_is_rejected(self):
        config = configuration()
        config['apps']['http']['servers']['https']['routes'] = [
            {'handler': 'reverse_proxy', 'upstreams': [{'dial': 'app:3000'}]}]
        result = self.check(config)
        self.assertNotEqual(result.returncode, 0)


if __name__ == '__main__':
    unittest.main()
