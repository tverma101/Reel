"""Exercise the fork's build entry point and registration parser without macOS or network."""
import hashlib
import importlib.util
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from unittest.mock import patch

HERE = Path(__file__).resolve().parent


class DependencyDownloadTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "Reel clone"
        (self.root / "other").mkdir(parents=True)
        shutil.copy2(HERE / "download_libs.sh", self.root / "other")
        self.lock_dir = self.root / "other/dependency-lock"
        self.lock_dir.mkdir()
        self.lib_lock = self.lock_dir / "iina-1.5.2-universal.sha256"
        self.lib_lock.write_text(hashlib.sha256(b"fixture library").hexdigest() + "  libfixture.dylib\n")
        self.tools_lock = self.lock_dir / "tools.sha256"
        pinned = [
            ("https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos", b"fixture executable"),
            ("https://github.com/iina/plugin-online-media/releases/download/v0.9.10/iina-plugin-ytdl-0.9.10.iinaplgz", b"fixture plugin"),
            ("https://github.com/iina/plugin-userscript/releases/download/v0.9.3/iina-plugin-userscript-0.9.3.iinaplgz", b"fixture plugin"),
            ("https://github.com/iina/plugin-opensub/releases/download/v0.9.6/iina-plugin-opensub-0.9.6.iinaplgz", b"fixture plugin"),
        ]
        self.tools_lock.write_text("".join(f"{hashlib.sha256(data).hexdigest()}  {url}\n" for url, data in pinned))
        self.bin = Path(self.temp.name) / "bin"
        self.bin.mkdir()
        curl = self.bin / "curl"
        curl.write_text("""#!/bin/bash
url=; output=
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) output="$2"; shift 2 ;;
    https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
case "$url" in
  https://iina.io/dylibs/1.5.2/universal/libfixture.dylib)
    [[ "$BAD_LIBRARY" == 1 ]] && { printf 'wrong bytes' > "$output"; exit 0; }
    printf '%s' 'fixture library' > "$output"
    [[ "$FAIL_LIBRARY" == 1 ]] && exit 22
    exit 0 ;;
  https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos)
    [[ "$BAD_EXECUTABLE" == 1 ]] && { printf 'wrong bytes' > "$output"; exit 0; }
    printf '%s' 'fixture executable' > "$output"
    [[ "$FAIL_EXECUTABLE" == 1 ]] && exit 22
    exit 0 ;;
  https://github.com/iina/plugin-*/releases/download/v*/*.iinaplgz)
    [[ "$BAD_PLUGIN" == 1 ]] && { printf 'wrong bytes' > "$output"; exit 0; }
    printf '%s' 'fixture plugin' > "$output"
    exit 0 ;;
  *) exit 22 ;;
esac
""")
        curl.chmod(0o755)

    def download(self, *, plugins=False, **env):
        args = ["bash", str(self.root / "other/download_libs.sh")]
        if not plugins:
            args.append("--skip-plugins")
        return subprocess.run(
            args,
            cwd=self.temp.name,
            env={**os.environ, "PATH": str(self.bin) + os.pathsep + os.environ["PATH"], **env},
            capture_output=True, text=True,
        )

    def test_renamed_checkout_downloads_into_own_tree(self):
        result = self.download()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "deps/lib/libfixture.dylib").read_text(), "fixture library")
        executable = self.root / "deps/executable/youtube-dl"
        self.assertEqual(executable.read_text(), "fixture executable")
        self.assertEqual(executable.stat().st_mode & 0o777, 0o755)

    def test_missing_lock_does_not_claim_success(self):
        self.lib_lock.unlink()
        self.assertNotEqual(self.download().returncode, 0)
        self.assertFalse((self.root / "deps").exists())

    def test_empty_duplicate_or_unsafe_lock_is_rejected(self):
        digest = hashlib.sha256(b"fixture library").hexdigest()
        for value in ("", f"{digest}  ../outside\n", f"{digest}  /absolute\n",
                      f"{digest}  lib with space.dylib\n", "bad  libfixture.dylib\n",
                      f"{digest}  libfixture.dylib\n{digest}  libfixture.dylib\n"):
            with self.subTest(value=value):
                self.lib_lock.write_text(value)
                self.assertNotEqual(self.download().returncode, 0)
                self.assertFalse((self.root / "deps").exists())

    def test_failed_download_preserves_existing_library(self):
        lib = self.root / "deps/lib/libfixture.dylib"
        lib.parent.mkdir(parents=True)
        lib.write_text("previous valid library")
        for failure in ("FAIL_LIBRARY", "BAD_LIBRARY"):
            result = self.download(**{failure: "1"})
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(lib.read_text(), "previous valid library")
            self.assertEqual(list(lib.parent.iterdir()), [lib])

    def test_failed_download_preserves_existing_executable(self):
        executable = self.root / "deps/executable/youtube-dl"
        executable.parent.mkdir(parents=True)
        executable.write_text("previous valid executable")
        for failure in ("FAIL_EXECUTABLE", "BAD_EXECUTABLE"):
            result = self.download(**{failure: "1"})
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(executable.read_text(), "previous valid executable")
            self.assertEqual(list(executable.parent.iterdir()), [executable])

    def test_plugin_checksum_failure_preserves_previous_plugin(self):
        plugin = self.root / "deps/plugins/iina-plugin-ytdl-old.iinaplgz"
        plugin.parent.mkdir(parents=True)
        plugin.write_text("previous valid plugin")
        self.assertNotEqual(self.download(plugins=True, BAD_PLUGIN="1").returncode, 0)
        self.assertEqual(list(plugin.parent.iterdir()), [plugin])
        self.assertEqual(plugin.read_text(), "previous valid plugin")
        self.assertEqual(self.download(plugins=True).returncode, 0)
        self.assertFalse(plugin.exists())
        self.assertEqual(len(list(plugin.parent.glob("*.iinaplgz"))), 3)

    def test_production_locks_match_project_linked_names(self):
        project = (HERE.parent / "iina.xcodeproj/project.pbxproj").read_text()
        linked = set(re.findall(r'path = "?deps/lib/(lib[^;"\n]+\.dylib)"?;', project))
        self.assertEqual(len(linked), 44)
        self.assertIn("libjxl.0.13.dylib", linked)
        self.assertNotIn("libjxl.0.11.dylib", linked)
        for arch in ("universal", "arm64", "x86_64"):
            entries = dict((name, digest) for digest, name in (
                line.split() for line in (HERE / f"dependency-lock/iina-1.5.2-{arch}.sha256").read_text().splitlines()
            ))
            self.assertEqual(set(entries), linked, arch)
            self.assertTrue(all(re.fullmatch(r"[a-f0-9]{64}", digest) for digest in entries.values()))



class RegistrationTests(unittest.TestCase):
    def test_only_reel_registrations_including_stale_paths(self):
        spec = importlib.util.spec_from_file_location("local_install", HERE / "manage-local-install.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        records = [
            ("com.colliderli.iina", "/Applications/IINA.app"),
            ("io.github.tverma101.reel", "/Applications/Reel.app"),
            ("io.github.tverma101.reel.OpenInIINA", "/Applications/Reel.app/Contents/PlugIns/OpenInIINA.appex"),
            ("io.github.tverma101.reel", "/Users/fixture/old/Reel.app"),
        ]
        dump = ("-" * 80 + "\n").join(
            "identifier: " + identifier + "\npath: " + path + " (0x1234)\n"
            for identifier, path in records
        )
        with patch.object(module, "run", return_value=dump):
            self.assertEqual(module.registrations(), [Path(records[1][1]), Path(records[3][1])])


class IconComposerCompatibilityTests(unittest.TestCase):
    def test_icon_metadata_is_compatible_with_xcode_26(self):
        # Upstream IINA 989f534c4af0 removed this Icon Composer 27 feature
        # to allow Xcode 26 builds. Keep Reel's artwork unchanged.
        icons = sorted((HERE.parent / "iina").glob("*.icon"))
        self.assertTrue(icons)
        for icon in icons:
            with self.subTest(icon=icon.name):
                metadata = json.loads((icon / "icon.json").read_text())
                self.assertNotIn("refractivity", metadata.get("features", []))
                for group in metadata["groups"]:
                    self.assertNotIn("refractivity", group)
                    for layer in group["layers"]:
                        if "image-name" in layer:
                            image = icon / "Assets" / layer["image-name"]
                            self.assertTrue(image.is_file(), image)
                            if image.suffix == ".svg":
                                ET.parse(image)


if __name__ == "__main__":
    unittest.main()
