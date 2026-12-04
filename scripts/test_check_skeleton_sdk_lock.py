import contextlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).parent))
import check_skeleton_sdk_lock as c  # noqa: E402


class CompareTests(unittest.TestCase):
    def test_lock_equals_tag_passes(self):
        self.assertEqual(c.compare("1.6.0", "1.6.0", "1.6.0", "1.6.0"), ([], []))

    def test_lock_behind_pypi_fails_naming_fix(self):
        errors, _ = c.compare("1.6.0", "1.6.0", "1.6.0", "1.5.0")
        self.assertEqual(len(errors), 1)
        self.assertIn("uv lock --upgrade-package biffo-plugin-sdk", errors[0])
        self.assertIn("_skeletons/plugin-template", errors[0])

    def test_source_ahead_of_tag_warns_not_fails(self):
        errors, warnings = c.compare("1.7.0", "1.6.0", "1.6.0", "1.6.0")
        self.assertEqual(errors, [])
        self.assertEqual(len(warnings), 1)
        self.assertIn("source 1.7.0 is unpublished", warnings[0])
        self.assertIn("stays on 1.6.0", warnings[0])

    def test_numeric_not_lexical(self):
        errors, _ = c.compare("1.10.0", "1.10.0", "1.10.0", "1.9.0")
        self.assertEqual(len(errors), 1)

    def test_tagged_but_unpublished_warns_not_fails(self):
        errors, warnings = c.compare("1.10.0", "1.10.0", "1.9.0", "1.9.0")
        self.assertEqual(errors, [])
        self.assertEqual(len(warnings), 1)
        self.assertIn("sdk-v1.10.0 is tagged, awaiting publish approval", warnings[0])

    def test_lock_behind_pypi_fails_even_with_a_newer_unpublished_tag(self):
        errors, warnings = c.compare("1.10.0", "1.10.0", "1.9.0", "1.8.0")
        self.assertEqual(len(errors), 1)
        self.assertIn("1.9.0 is published on PyPI", errors[0])
        self.assertEqual(len(warnings), 1)


class ParseTests(unittest.TestCase):
    def test_newest_tag_numeric(self):
        self.assertEqual(c.newest_sdk_tag(["sdk-v1.9.0", "sdk-v1.10.0", "core-v9.0.0"]), "1.10.0")

    def test_no_tags(self):
        self.assertIsNone(c.newest_sdk_tag(["core-v1.0.0"]))

    def test_lock_version(self):
        lock = (
            'version = 1\n[[package]]\nname = "x"\nversion = "9"\n'
            '[[package]]\nname = "biffo-plugin-sdk"\nversion = "1.6.0"\n'
        )
        self.assertEqual(c.lock_sdk_version(lock), "1.6.0")

    def test_newest_pypi_version_skips_yanked_empty_and_prereleases(self):
        payload = json.dumps(
            {
                "releases": {
                    "1.9.0": [{"yanked": False}],
                    "1.10.0": [{"yanked": False}, {"yanked": True}],
                    "1.11.0": [{"yanked": True}],
                    "1.12.0": [],
                    "1.13.0rc1": [{"yanked": False}],
                }
            }
        )
        self.assertEqual(c.newest_pypi_version(payload), "1.10.0")

    def test_newest_pypi_version_with_nothing_installable_raises(self):
        with self.assertRaises(ValueError):
            c.newest_pypi_version('{"releases": {}}')


class MainTests(unittest.TestCase):
    """main() against a fixture tree: tag 1.10.0, source 1.10.0, lock 1.9.0."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for path, text in (
            (c.SDK_PYPROJECT, '[project]\nversion = "1.10.0"\n'),
            (c.SKELETON_LOCK, '[[package]]\nname = "biffo-plugin-sdk"\nversion = "1.9.0"\n'),
        ):
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            (self.root / path).write_text(text)
        tags = subprocess.CompletedProcess([], 0, stdout="sdk-v1.9.0\nsdk-v1.10.0\n")
        patcher = mock.patch.object(c.subprocess, "run", return_value=tags)
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_main(self, **urlopen):
        out = io.StringIO()
        with mock.patch.object(c.urllib.request, "urlopen", **urlopen):
            with contextlib.redirect_stdout(out):
                code = c.main(str(self.root))
        return code, out.getvalue()

    def pypi(self, *versions):
        body = json.dumps({"releases": {v: [{"yanked": False}] for v in versions}})
        return {"return_value": io.BytesIO(body.encode())}

    def test_awaiting_publish_passes_with_warning(self):
        code, out = self.run_main(**self.pypi("1.9.0"))
        self.assertEqual(code, 0)
        self.assertIn("::warning::sdk-v1.10.0 is tagged, awaiting publish approval", out)
        self.assertNotIn("::error::", out)

    def test_published_and_lock_behind_fails(self):
        code, out = self.run_main(**self.pypi("1.9.0", "1.10.0"))
        self.assertEqual(code, 1)
        self.assertIn("::error::skeleton lock pins biffo-plugin-sdk 1.9.0", out)

    def test_unreachable_registry_fails_explicitly(self):
        code, out = self.run_main(side_effect=urllib.error.URLError("unreachable"))
        self.assertEqual(code, 1)
        self.assertIn("::error::PyPI lookup failed", out)
        self.assertNotIn("OK:", out)

    def test_unreadable_registry_response_fails_explicitly(self):
        for body in (b"<html>", b"{}", b"[]", b'{"releases": []}'):
            with self.subTest(body=body):
                code, out = self.run_main(return_value=io.BytesIO(body))
                self.assertEqual(code, 1)
                self.assertIn("::error::PyPI lookup failed", out)


if __name__ == "__main__":
    unittest.main()
