import argparse
import json
import unittest
from unittest.mock import Mock, patch

import install


class InstallationTests(unittest.TestCase):
    def test_only_lan(self):
        self.assertEqual(install.local_ip("192.168.50.10"), "192.168.50.10")
        for host in ("203.0.113.1", "127.0.0.1", "example.org"):
            with self.assertRaises((argparse.ArgumentTypeError, ValueError)):
                install.local_ip(host)

    @patch("install.http.client.HTTPConnection")
    def test_github_source(self, connection):
        conn = connection.return_value
        login = Mock(status=200)
        login.read.return_value = b'{"ok":true}'
        login.getheader.return_value = "jarvis_session=mock; Path=/; HttpOnly; SameSite=Lax"
        result = Mock(status=200)
        result.read.return_value = b'{"ok":true,"plugin":{"id":"jellyfin-music","version":"0.1.3"}}'
        conn.getresponse.side_effect = [login, result]
        self.assertEqual(install.install("192.168.50.10", 8080, "example"), "0.1.3")
        connection.assert_called_once_with("192.168.50.10", 8080, timeout=90)
        first, second = conn.request.call_args_list
        self.assertEqual(first.args[:2], ("POST", "/api/login"))
        self.assertEqual(second.args[:2], ("POST", "/api/plugins/install"))
        self.assertEqual(json.loads(second.args[2]), {
            "repo": "Erlenwald/yajarvis-jellyfin-music", "id": "jellyfin-music"
        })
        self.assertEqual(second.args[3]["Cookie"], "jarvis_session=mock")
        self.assertEqual(second.args[3]["X-Jarvis"], "1")

    @patch("install.http.client.HTTPConnection")
    def test_no_install_without_session(self, connection):
        conn = connection.return_value
        response = conn.getresponse.return_value
        response.status = 200
        response.read.return_value = b'{"ok":true}'
        response.getheader.return_value = ""
        with self.assertRaises(SystemExit):
            install.install("192.168.50.10", 8080, "example")
        self.assertEqual(conn.request.call_count, 1)
        conn.close.assert_called_once()
