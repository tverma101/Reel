"""Exercise the fork's build entry point and registration parser without macOS or network."""
import importlib.util
import json
import os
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
  */filelist.txt)
    [[ "$FAIL_LIST" == 1 ]] && exit 22
    printf '%s\\n' "$FAKE_LIST" ;;
  */libfixture.dylib)
    printf '%s' 'fixture library' > "$output"
    [[ "$FAIL_LIBRARY" == 1 ]] && exit 22
    exit 0 ;;
  */yt-dlp_macos)
    printf '%s' 'fixture executable' > "$output"
    [[ "$FAIL_EXECUTABLE" == 1 ]] && exit 22
    exit 0 ;;
  *) exit 22 ;;
esac
""")
        curl.chmod(0o755)

    def download(self, **env):
        return subprocess.run(
            ["bash", str(self.root / "other/download_libs.sh"), "--skip-plugins"],
            cwd=self.temp.name,
            env={**os.environ, "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
                 "FAKE_LIST": "libfixture.dylib", **env},
            capture_output=True, text=True,
        )

    def test_renamed_checkout_downloads_into_own_tree(self):
        result = self.download()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "deps/lib/libfixture.dylib").read_text(), "fixture library")
        executable = self.root / "deps/executable/youtube-dl"
        self.assertEqual(executable.read_text(), "fixture executable")
        self.assertEqual(executable.stat().st_mode & 0o777, 0o755)

    def test_failed_list_does_not_claim_success(self):
        self.assertNotEqual(self.download(FAIL_LIST="1").returncode, 0)
        self.assertFalse((self.root / "deps").exists())

    def test_empty_or_unsafe_list_is_rejected(self):
        for value in ("", "../outside", "/absolute", "lib with space.dylib"):
            with self.subTest(value=value):
                self.assertNotEqual(self.download(FAKE_LIST=value).returncode, 0)
                self.assertFalse((self.root / "deps").exists())

    def test_failed_download_preserves_existing_library(self):
        lib = self.root / "deps/lib/libfixture.dylib"
        lib.parent.mkdir(parents=True)
        lib.write_text("previous valid library")
        result = self.download(FAIL_LIBRARY="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(lib.read_text(), "previous valid library")
        self.assertEqual(list(lib.parent.iterdir()), [lib])

    def test_failed_download_preserves_existing_executable(self):
        executable = self.root / "deps/executable/youtube-dl"
        executable.parent.mkdir(parents=True)
        executable.write_text("previous valid executable")
        result = self.download(FAIL_EXECUTABLE="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(executable.read_text(), "previous valid executable")
        self.assertEqual(list(executable.parent.iterdir()), [executable])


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
