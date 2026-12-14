#!/usr/bin/env python3
"""Tests for the canonical version grammar and ordering."""

import os
import subprocess
import sys
import unittest

TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
SCRIPTS_DIR = os.path.dirname(TESTS_DIR)
MODULE_PATH = os.path.join(SCRIPTS_DIR, "source_files", "version_compare.py")
sys.path.insert(0, os.path.join(SCRIPTS_DIR, "source_files"))

import version_compare  # noqa: E402  (path is set up above)


VALID_VERSIONS = (
    "3.0.1",
    "3.0.1-RC1",
    "3.0.1-beta.2",
    "1.00.1",
    "0.14.0",
    "1.2.3-SNAPSHOT",
    "1.2.3-alpha-1",
    "1.2.3-RC.1",
    "000.000.000",
    "1.2.3-rc.1.2-3",
)

INVALID_VERSIONS = (
    "",
    "v3.0.1",
    "3.0",
    "3",
    "3.0.1-",
    "1..2",
    "..",
    "3.0.1-rc_1",
    ".1.2",
    "1.2.",
    "1.2.3.4",
    "-1.2.3",
    "1.2.3-RC.",
    "1.2.3-RC..1",
    "1.2.3--RC1",
    "1.2.3/RC",
    "1.2.3 RC",
)


class GrammarTests(unittest.TestCase):
    def test_accepts_well_formed_versions(self):
        for version in VALID_VERSIONS:
            with self.subTest(version=version):
                self.assertTrue(version_compare.is_well_formed(version))
                core, identifiers = version_compare.parse(version)
                self.assertEqual(3, len(core))
                self.assertTrue(all(isinstance(part, int) for part in core))
                if identifiers is not None:
                    self.assertTrue(identifiers)
                    self.assertTrue(all(isinstance(part, str) for part in identifiers))

    def test_rejects_malformed_versions(self):
        for version in INVALID_VERSIONS:
            with self.subTest(version=version):
                self.assertFalse(version_compare.is_well_formed(version))
                with self.assertRaises(ValueError):
                    version_compare.parse(version)

    def test_parse_keeps_numeric_core_and_identifiers(self):
        self.assertEqual(
            ((3, 0, 1), None), version_compare.parse("3.0.1")
        )
        self.assertEqual(
            ((1, 0, 1), ("beta", "2")), version_compare.parse("1.00.1-beta.2")
        )
        self.assertEqual(
            ((1, 2, 3), ("alpha", "1")), version_compare.parse("1.2.3-alpha-1")
        )


class OrderingTests(unittest.TestCase):
    def test_numeric_triple(self):
        self.assertEqual(-1, version_compare.compare("2.9.9", "3.0.0"))
        self.assertEqual(1, version_compare.compare("3.0.10", "3.0.9"))
        self.assertEqual(0, version_compare.compare("1.00.1", "1.0.1"))
        self.assertEqual(0, version_compare.compare("3.0.1", "3.0.1"))

    def test_release_is_newer_than_prerelease(self):
        self.assertEqual(1, version_compare.compare("3.0.1", "3.0.1-RC1"))
        self.assertEqual(-1, version_compare.compare("3.0.1-RC1", "3.0.1"))

    def test_prerelease_ordering(self):
        self.assertEqual(1, version_compare.compare("3.0.1-RC1", "3.0.1-beta.2"))
        self.assertEqual(1, version_compare.compare("3.0.1-RC2", "3.0.1-RC10"))
        self.assertEqual(0, version_compare.compare("3.0.1-RC1", "3.0.1-rc1"))
        self.assertEqual(0, version_compare.compare("3.0.1-rc.1", "3.0.1-rc-1"))
        self.assertEqual(-1, version_compare.compare("3.0.1-RC1", "3.0.1-RC1.1"))
        self.assertEqual(1, version_compare.compare("3.0.1-RC1.1", "3.0.1-RC1"))
        self.assertEqual(-1, version_compare.compare("3.0.1-2", "3.0.1-10"))

    def test_invalid_input_raises(self):
        for left, right in (("v3.0.1", "3.0.1"), ("3.0.1", "3.0"), ("", "3.0.1")):
            with self.subTest(left=left, right=right):
                with self.assertRaises(ValueError):
                    version_compare.compare(left, right)

    def test_is_newer(self):
        self.assertTrue(version_compare.is_newer("3.0.1", "3.0.0"))
        self.assertFalse(version_compare.is_newer("3.0.0", "3.0.1"))
        self.assertFalse(version_compare.is_newer("3.0.1", "3.0.1"))
        self.assertTrue(version_compare.is_newer("3.0.1", "3.0.1-RC1"))
        with self.assertRaises(ValueError):
            version_compare.is_newer("v3.0.1", "3.0.1")

    def test_highest(self):
        self.assertEqual(
            "3.0.1",
            version_compare.highest(["3.0.1", "2.9.9", "3.0.1-RC1"]),
        )
        self.assertEqual(
            "1.2.3",
            version_compare.highest(["1.2.3-beta", "1.2.3"]),
        )
        self.assertEqual(
            "1.00.1",
            version_compare.highest(["1.00.1", "1.0.1"]),
        )
        self.assertEqual(
            "3.0.1-RC2",
            version_compare.highest(["3.0.1-RC10", "3.0.1-RC2"]),
        )
        self.assertEqual(
            "3.0.1-10",
            version_compare.highest(["3.0.1-2", "3.0.1-10"]),
        )
        with self.assertRaises(ValueError):
            version_compare.highest([])
        with self.assertRaises(ValueError):
            version_compare.highest(["3.0.1", "not-a-version"])


class CommandLineTests(unittest.TestCase):
    def run_cli(self, *arguments, stdin=None):
        return subprocess.run(
            [sys.executable, MODULE_PATH, *arguments],
            input=stdin,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_validate_exit_codes(self):
        self.assertEqual(0, self.run_cli("validate", "3.0.1").returncode)
        self.assertEqual(1, self.run_cli("validate", "v3.0.1").returncode)

    def test_compare_prints_result(self):
        result = self.run_cli("compare", "2.9.9", "3.0.0")
        self.assertEqual(0, result.returncode)
        self.assertEqual("-1\n", result.stdout)

    def test_newer_exit_codes(self):
        self.assertEqual(0, self.run_cli("newer", "3.0.1", "3.0.0").returncode)
        self.assertEqual(1, self.run_cli("newer", "3.0.0", "3.0.1").returncode)

    def test_highest_reads_stdin(self):
        result = self.run_cli("highest", stdin="3.0.1\n2.9.9\n3.0.1-RC1\n")
        self.assertEqual(0, result.returncode)
        self.assertEqual("3.0.1\n", result.stdout)

    def test_usage_errors_exit_2(self):
        for arguments in (
            (),
            ("unknown",),
            ("compare", "3.0.1"),
            ("newer", "3.0.1"),
            ("validate",),
            ("highest", "3.0.1"),
        ):
            with self.subTest(arguments=arguments):
                result = self.run_cli(*arguments)
                self.assertEqual(2, result.returncode)
                self.assertTrue(result.stderr)

    def test_invalid_input_exits_2_with_stderr(self):
        for arguments in (
            ("compare", "3.0.1", "v3.0.1"),
            ("newer", "3.0.1", "3.0"),
        ):
            with self.subTest(arguments=arguments):
                result = self.run_cli(*arguments)
                self.assertEqual(2, result.returncode)
                self.assertTrue(result.stderr)

    def test_highest_rejects_empty_and_invalid_input(self):
        result = self.run_cli("highest", stdin="")
        self.assertEqual(2, result.returncode)
        self.assertTrue(result.stderr)
        result = self.run_cli("highest", stdin="3.0.1\nnot-a-version\n")
        self.assertEqual(2, result.returncode)
        self.assertTrue(result.stderr)


if __name__ == "__main__":
    unittest.main()
