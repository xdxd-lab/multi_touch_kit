"""Offline restore tests. Every invocation uses a disposable HOME."""

import hashlib
import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[2]
RESTORE = ROOT / "scripts/restore-local-state.sh"
BACKUP = ROOT / "scripts/backup-local-state.sh"
ARCHIVE_ROOT = "MultiTouchKit-local-state/"


class RestoreTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.scratch = Path(temp.name)
        self.home = self.scratch / "destination"
        self.home.mkdir()
        self.archive = self.scratch / "state.zip"

    def run_script(self, script, home, *args):
        return subprocess.run(
            [str(script), *map(str, args)],
            cwd=self.scratch,
            env={**os.environ, "HOME": str(home), "TMPDIR": str(self.scratch)},
            capture_output=True,
            text=True,
            timeout=15,
        )

    def restore(self, *options):
        return self.run_script(RESTORE, self.home, *options, self.archive)

    @staticmethod
    def record(path, data):
        return f"{hashlib.sha256(data).hexdigest()}  {path}\n"

    def write_archive(self, files, manifest=None, extra=()):
        if manifest is None:
            manifest = "".join(self.record(path, data) for path, data in files.items())
        with zipfile.ZipFile(self.archive, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.writestr(ARCHIVE_ROOT + "MANIFEST.txt", manifest)
            for path, data in files.items():
                archive.writestr(ARCHIVE_ROOT + path, data)
            for entry, data in extra:
                archive.writestr(entry, data)

    def assert_rejected(self, result, diagnostic):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(diagnostic, result.stderr)

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

    def test_unexpected_archive_root_is_rejected(self):
        self.write_archive({"home/report.txt": b"safe"}, extra=[("unexpected.txt", b"safe")])
        self.assert_rejected(self.restore(), "ZIP")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_archive_structure_checked_before_reading_manifest(self):
        self.write_archive(
            {"home/report.txt": b"safe"},
            manifest="invalid row\n",
            extra=[(ARCHIVE_ROOT + "home/REPORT.txt", b"alias")],
        )
        self.assert_rejected(self.restore(), "ZIP")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_archive_member_with_parent_component_is_rejected(self):
        self.write_archive(
            {"home/report.txt": b"safe"},
            extra=[(ARCHIVE_ROOT + "home/folder/../other.txt", b"safe")],
        )
        self.assert_rejected(self.restore(), "ZIP")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_duplicate_manifest_rows_are_rejected(self):
        path = "home/report.txt"
        content = b"safe"
        self.write_archive({path: content}, manifest=self.record(path, content) * 2)
        self.assert_rejected(self.restore(), "MANIFEST")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_manifest_structure_checked_before_file_contents(self):
        path = "home/report.txt"
        self.write_archive(
            {path: b"actual"}, manifest=self.record(path, b"different") + "invalid row\n"
        )
        self.assert_rejected(self.restore(), "MANIFEST")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_manifest_path_with_parent_component_is_rejected(self):
        self.write_archive(
            {"home/report.txt": b"safe"},
            manifest=self.record("home/folder/../report.txt", b"safe"),
        )
        self.assert_rejected(self.restore(), "MANIFEST")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_failed_hash_prevents_any_restore(self):
        self.write_archive(
            {"home/first.txt": b"first", "home/second.txt": b"second"},
            manifest=self.record("home/first.txt", b"first")
            + self.record("home/second.txt", b"wrong"),
        )
        self.assert_rejected(self.restore(), "SHA-256")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_unlisted_regular_member_is_not_restored(self):
        self.write_archive(
            {"home/report.txt": b"safe"},
            extra=[(ARCHIVE_ROOT + "home/unlisted.txt", b"extra")],
        )
        self.assert_success(self.restore())
        self.assertEqual([path.name for path in self.home.iterdir()], ["report.txt"])

    def test_source_link_entry_rejected(self):
        entry = zipfile.ZipInfo(ARCHIVE_ROOT + "home/linked")
        entry.create_system = 3
        entry.external_attr = (stat.S_IFLNK | 0o777) << 16
        self.write_archive({"home/report.txt": b"safe"}, extra=[(entry, b"report.txt")])
        self.assert_rejected(self.restore(), "ZIP")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_destination_link_rejected_before_restoring_any_file(self):
        link_target = self.home / "ordinary"
        link_target.mkdir()
        (self.home / "linked").symlink_to(link_target, target_is_directory=True)
        self.write_archive({"home/first.txt": b"first", "home/linked/second.txt": b"second"})
        for options in ((), ("--force",), ("--dry-run",)):
            with self.subTest(options=options):
                self.assert_rejected(self.restore(*options), "目的地")
                self.assertFalse((self.home / "first.txt").exists())
                self.assertEqual(list(link_target.iterdir()), [])

    def test_destination_leaf_link_is_not_followed_or_replaced(self):
        target = self.home / "ordinary.txt"
        target.write_bytes(b"original")
        link = self.home / "report.txt"
        link.symlink_to(target)
        self.write_archive({"home/report.txt": b"archive"})
        self.assert_rejected(self.restore("--force"), "目的地")
        self.assertTrue(link.is_symlink())
        self.assertEqual(target.read_bytes(), b"original")

    def test_old_format_round_trip_and_options(self):
        source = self.scratch / "source"
        relative = Path("Projects/MultiTouchKitUnityTest/Assets/觸控 圖.txt")
        (source / relative).parent.mkdir(parents=True)
        (source / relative).write_bytes(b"original asset")
        (source / relative).chmod(0o640)
        (source / "ilitek-probe.csv").write_bytes(b"synthetic fixture")
        self.assert_success(self.run_script(BACKUP, source, "-o", self.archive))

        self.assert_success(self.restore("--dry-run"))
        self.assertEqual(list(self.home.iterdir()), [])
        self.assert_success(self.restore())
        asset = self.home / relative
        self.assertEqual(asset.read_bytes(), b"original asset")
        self.assertEqual(stat.S_IMODE(asset.stat().st_mode), 0o640)
        self.assertEqual((self.home / "ilitek-probe.csv").read_bytes(), b"synthetic fixture")
        asset.write_bytes(b"local edit")
        self.assert_success(self.restore())
        self.assertEqual(asset.read_bytes(), b"local edit")
        self.assert_success(self.restore("--force", "--dry-run"))
        self.assertEqual(asset.read_bytes(), b"local edit")
        self.assert_success(self.restore("--force"))
        self.assertEqual(asset.read_bytes(), b"original asset")


if __name__ == "__main__":
    unittest.main()
