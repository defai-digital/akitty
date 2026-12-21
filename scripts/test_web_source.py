"""Verify the private Desktop source handoff without an external checkout."""

import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest import mock

web = runpy.run_path(str(Path(__file__).with_name("web-source.py")))


class WebSourceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.commit = web["git"]("rev-parse", "HEAD").decode().strip()
        cls.package = json.loads(web["git"]("show", cls.commit + ":packages/akitty-web/package.json"))
        cls.version = cls.package["version"]
        cls.files = web["snapshot"](cls.commit, cls.version)

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "web"
        web["export"](self.path, self.files, self.version)

    def verify(self, desktop=False):
        web["verify"](self.path, self.files, self.version, desktop=desktop)

    def test_repeatable_from_the_selected_commit_and_never_overwrites(self):
        second = web["snapshot"](self.commit, self.version)
        self.assertEqual(self.files, second)
        manifest = json.loads(self.files["SOURCE.json"])
        self.assertEqual(manifest["commit"], self.commit)
        self.assertEqual(manifest["version"], self.version)
        self.assertNotIn("releaseTag", manifest)
        self.assertTrue(web["ROOT_FILES"].issubset(manifest["files"]))
        self.assertTrue({"lib/engine.test.ts", "test/consumer/main.ts", "types/index.d.ts"}.issubset(manifest["files"]))
        self.assertFalse({"package.json", "package-lock.json", "playwright.config.ts"} & manifest["files"].keys())
        with self.assertRaises(FileExistsError):
            web["export"](self.path, self.files, self.version)
        self.verify()

    def test_desktop_import_keeps_the_renderer_and_excludes_the_phone_client(self):
        entry = f"{self.commit}:{web['PACKAGE']}/remote/main.ts"
        self.assertEqual(web["git"]("cat-file", "-t", entry), b"blob\n")
        self.assertIn("lib/renderer.ts", self.files)
        self.assertEqual([name for name in self.files if "remote" in name.split("/")[:-1]], [])

    def test_previous_web_pin_still_reproduces_its_original_file_set(self):
        # That tree included the phone client under lib/. A new exclusion
        # in the snapshot reader would change an already pinned import.
        revision = "906fc12aefb6a625580185975cfe282d0ac8777d"
        try:
            web["git"]("rev-parse", "--verify", "--quiet", revision + "^{commit}")
        except subprocess.CalledProcessError:
            if web["git"]("rev-parse", "--is-shallow-repository").strip() == b"true":
                self.skipTest("Earlier Web pin unavailable in a shallow checkout")
            raise
        files = web["snapshot"](revision, "0.6.32")
        self.assertIn("lib/remote/main.ts", files)
        self.assertEqual(web["digest"](files["SOURCE.json"]),
                         "513722cdcc6b13077f0d9e3b52bc070e85b5bdd9f36b4eae93684f29208e31be")

    def test_partial_exports_leave_no_files_and_can_be_retried(self):
        output = self.path.parent / "retry"
        with self.assertRaises(TypeError):
            web["export"](output, dict(self.files, **{"types/index.d.ts": None}), self.version)
        self.assertFalse(output.exists())
        web["export"](output, self.files, self.version)
        self.assertEqual((output / "SOURCE.json").read_bytes(), self.files["SOURCE.json"])
        self.assertFalse((output / "akitty-vt.wasm").stat().st_mode & 0o111)

    def test_source_permissions_normalize_only_the_linkers_wasm_flag(self):
        allowed = web["allowed_mode"]
        for mode in ["100644", "100755", "120000"]:
            self.assertEqual(allowed("lib/index.ts", mode), mode == "100644")
            self.assertEqual(allowed("scripts/build-wasm.sh", mode), mode == "100755")
            self.assertEqual(allowed("akitty-vt.wasm", mode), mode in {"100644", "100755"})

    def test_native_tag_and_web_version_are_independent_pins(self):
        check = web["check_tag"]
        git = mock.Mock(return_value=(self.commit + "\n").encode())
        with mock.patch.dict(check.__globals__, git=git):
            check(self.commit, "v1.4.1")
            git.assert_called_once_with("rev-parse", "--verify", "--quiet", "refs/tags/v1.4.1^{commit}")
            git.return_value = b"0" * 40
            with self.assertRaisesRegex(ValueError, "does not identify"):
                check(self.commit, "v1.4.1")
            git.side_effect = subprocess.CalledProcessError(1, "git")
            with self.assertRaisesRegex(ValueError, "Missing local"):
                check(self.commit, "v1.4.1")

    def test_rejects_unpinned_revision_version_or_tag(self):
        for args in [("main", self.version), (self.commit[:7], self.version),
                     (self.commit, "0.0.0"), (self.commit, self.version, "HEAD")]:
            with self.subTest(args=args), self.assertRaises(ValueError):
                web["snapshot"](*args)

    def test_replacing_both_the_payload_and_manifest_still_fails(self):
        manifest = self.path / "SOURCE.json"
        edited = json.loads(manifest.read_bytes())
        payload = self.path / "lib/index.ts"
        changed = b"export {}\n"
        payload.write_bytes(changed)
        edited["files"]["lib/index.ts"] = web["digest"](changed)
        manifest.write_text(json.dumps(edited, indent=2) + "\n")
        with self.assertRaisesRegex(ValueError, "mismatch"):
            self.verify()
        manifest.write_bytes(self.files["SOURCE.json"])
        with self.assertRaisesRegex(ValueError, "lib/index.ts"):
            self.verify()

    def test_missing_license_added_file_oversize_and_links(self):
        license_file = self.path / "LICENSE"
        license_file.unlink()
        with self.assertRaisesRegex(ValueError, "Missing"):
            self.verify()
        license_file.write_bytes(self.files["LICENSE"])
        extra = self.path / "lib/extra.ts"
        extra.touch()
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.verify()
        extra.unlink()
        empty = self.path / "lib/unrecorded"
        empty.mkdir()
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.verify()
        empty.rmdir()
        script = self.path / "scripts/build-wasm.sh"
        script.chmod(0o644)
        with self.assertRaisesRegex(ValueError, "executable"):
            self.verify()
        script.chmod(0o755)
        binary = self.path / "akitty-vt.wasm"
        binary.write_bytes(b"x" * (web["MAX_FILE"] + 1))
        with self.assertRaisesRegex(ValueError, "Excessive"):
            self.verify()
        binary.unlink()
        binary.symlink_to(license_file)
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            self.verify()

    def test_desktop_owns_packaging_but_must_keep_its_private_identity_and_exports(self):
        for name in web["HOST_FILES"]:
            (self.path / name).touch()
        package = self.path / "package.json"
        host = dict(self.package, scripts={"test": "vitest run"}, devDependencies={"typescript": "catalog:"})
        package.write_text(json.dumps(host))
        (self.path / "node_modules").mkdir()
        with self.assertRaises(ValueError):
            self.verify()
        hook = self.path / "scripts/verify-source.mjs"
        hook.write_text("throw Error('Must never run the host hook')")
        note = self.path / "UPSTREAM.md"
        link = f"{web['REPOSITORY']}/tree/{self.commit}/{web['PACKAGE']}"
        for source, version in [(link + "-other", self.version), (link + "/lib", self.version),
                                ("", self.version), (link, "0.0.0"), (link, self.version + "-dev")]:
            note.write_text(f"Version {version}\n{source}")
            with self.subTest(source=source, version=version), self.assertRaisesRegex(ValueError, "provenance"):
                self.verify(desktop=True)
        note.write_text(f"Version {self.version}\n{link}")
        self.verify(desktop=True)
        hook.write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "hook"):
            self.verify(desktop=True)
        hook.write_text("export {}")
        for edit in (dict(private=False), dict(name="alternative"), dict(exports={}), dict(version="0.0.0")):
            package.write_text(json.dumps(dict(host, **edit)))
            with self.subTest(edit=edit), self.assertRaisesRegex(ValueError, "identity"):
                self.verify(desktop=True)


if __name__ == "__main__":
    unittest.main()
