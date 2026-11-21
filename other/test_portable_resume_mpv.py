#!/usr/bin/env python3
"""Check the bundled libmpv's on_preloaded hook semantics the portable resume relies on.

Runs a bare libmpv (config=no, vo=null, ao=null, pause=yes) through ctypes — no Reel AppKit, no
window, no audio output. A synthetic 10-second WAV is loaded and moved between directories while
the test drives file-local `start` the same way MPVController.preparePortableResume does: native
resume for a path mpv already knows, a hook-set start standing in for the Swift fingerprint match
(not a claim of full app integration), no leakage into an unmatched file, and an explicit user
start winning over the hook. Needs the bundled deps (`deps/lib/libmpv.2.dylib`).
"""

import os
from pathlib import Path
import ctypes
import hashlib
import sys
import tempfile
import unittest
import wave


ROOT = Path(__file__).resolve().parents[1]
LIBMPV = ROOT / "deps/lib/libmpv.2.dylib"

# libmpv's bundled dependencies are located by DYLD_LIBRARY_PATH, which dyld reads at process
# start; re-exec once so the ctypes load resolves them.
if LIBMPV.is_file() and str(LIBMPV.parent) not in os.environ.get("DYLD_LIBRARY_PATH", "").split(":"):
    if os.environ.get("REEL_MPV_TEST_REEXECED") == "1":
        raise SystemExit("The interpreter stripped DYLD_LIBRARY_PATH; run this check with a non-system Python.")
    env = os.environ.copy()
    env["DYLD_LIBRARY_PATH"] = str(LIBMPV.parent)
    env["REEL_MPV_TEST_REEXECED"] = "1"
    os.execve(sys.executable, [sys.executable, *sys.argv], env)

MPV_EVENT_NONE = 0
MPV_EVENT_SHUTDOWN = 1
MPV_EVENT_PLAYBACK_RESTART = 21
MPV_EVENT_HOOK = 25
MPV_FORMAT_DOUBLE = 5


class MpvEvent(ctypes.Structure):
    _fields_ = [("event_id", ctypes.c_int), ("error", ctypes.c_int),
                ("reply_userdata", ctypes.c_uint64), ("data", ctypes.c_void_p)]


class MpvEventHook(ctypes.Structure):
    _fields_ = [("name", ctypes.c_char_p), ("id", ctypes.c_uint64)]


class Mpv:
    def __init__(self):
        self.lib = ctypes.CDLL(str(LIBMPV))
        lib = self.lib
        lib.mpv_create.restype = ctypes.c_void_p
        lib.mpv_set_option_string.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p]
        lib.mpv_initialize.argtypes = [ctypes.c_void_p]
        lib.mpv_hook_add.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_char_p, ctypes.c_int]
        lib.mpv_hook_continue.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
        lib.mpv_wait_event.restype = ctypes.POINTER(MpvEvent)
        lib.mpv_wait_event.argtypes = [ctypes.c_void_p, ctypes.c_double]
        lib.mpv_command.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_char_p)]
        lib.mpv_get_property_string.restype = ctypes.c_void_p
        lib.mpv_get_property_string.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        lib.mpv_set_property_string.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p]
        lib.mpv_get_property.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int,
                                         ctypes.c_void_p]
        lib.mpv_free.argtypes = [ctypes.c_void_p]
        lib.mpv_terminate_destroy.argtypes = [ctypes.c_void_p]
        self.handle = lib.mpv_create()
        assert self.handle, "mpv_create failed"

    def option(self, name, value):
        status = self.lib.mpv_set_option_string(self.handle, name.encode(), value.encode())
        assert status >= 0, f"option {name}={value} rejected: {status}"

    def string(self, name):
        raw = self.lib.mpv_get_property_string(self.handle, name.encode())
        if not raw:
            return None
        try:
            return ctypes.cast(raw, ctypes.c_char_p).value.decode()
        finally:
            self.lib.mpv_free(raw)

    def double(self, name):
        value = ctypes.c_double()
        status = self.lib.mpv_get_property(self.handle, name.encode(), MPV_FORMAT_DOUBLE,
                                           ctypes.byref(value))
        return value.value if status >= 0 else None

    def set_string(self, name, value):
        status = self.lib.mpv_set_property_string(self.handle, name.encode(), value.encode())
        assert status >= 0, f"set {name}={value}: {status}"

    def command(self, *args):
        argv = (ctypes.c_char_p * (len(args) + 1))()
        for i, arg in enumerate(args):
            argv[i] = arg.encode()
        argv[len(args)] = None
        status = self.lib.mpv_command(self.handle, argv)
        assert status >= 0, f"command {args}: {status}"

    def event(self, timeout=10.0):
        return self.lib.mpv_wait_event(self.handle, timeout).contents

    def destroy(self):
        self.lib.mpv_terminate_destroy(self.handle)


def make_wav(path, seconds=10):
    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(2)
        wav.setsampwidth(2)
        wav.setframerate(48000)
        wav.writeframes(b"\x00" * seconds * 48000 * 4)


@unittest.skipUnless(LIBMPV.is_file(), "bundled libmpv required (deps/lib/libmpv.2.dylib)")
class PortableResumeSemantics(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory(prefix="reel-portable-mpv-")
        work = Path(cls.folder.name)
        cls.watch_later = work / "watch-later"
        cls.watch_later.mkdir()
        dir_a, dir_b = work / "a", work / "b"
        dir_a.mkdir()
        dir_b.mkdir()
        cls.media = dir_a / "clip.wav"
        cls.moved = dir_b / "clip.wav"
        cls.other = dir_b / "other.wav"
        make_wav(cls.media)
        make_wav(cls.other)
        cls.mpv = cls._make_mpv()

    @classmethod
    def tearDownClass(cls):
        cls.mpv.destroy()
        cls.folder.cleanup()

    def hook_and_continue(self, hook_id, set_start=None, with_playlist_id=False):
        """Sample the fields the production hook reads, optionally set start, then continue."""
        fields = {"start": self.mpv.string("file-local-options/start")}
        if with_playlist_id:
            pos = self.mpv.string("playlist-playing-pos")
            fields["playlist-playing-pos"] = pos
            fields["playlist-id"] = (self.mpv.string(f"playlist/{pos}/id")
                                     if pos is not None else None)
        if set_start is not None:
            self.mpv.set_string("file-local-options/start", set_start)
        self.mpv.lib.mpv_hook_continue(self.mpv.handle, hook_id)
        return fields

    def load_and_restart(self, hook_body, *command_args):
        """Run one loadfile through its hook, then return (hook fields, restart position)."""
        fields = {}
        self.mpv.command(*command_args)
        for _ in range(200):
            event = self.mpv.event()
            if event.event_id == MPV_EVENT_NONE:
                break
            if event.event_id == MPV_EVENT_HOOK:
                hook = MpvEventHook.from_address(event.data)
                self.assertEqual(hook.name, b"on_preloaded")
                fields.update(hook_body(hook.id))
            elif event.event_id == MPV_EVENT_PLAYBACK_RESTART:
                return fields, self.mpv.double("time-pos")
            elif event.event_id == MPV_EVENT_SHUTDOWN:
                self.fail(f"mpv shut down before restart: {command_args}")
        self.fail(f"no playback restart after {command_args}")

    def test_hook_start_semantics(self):
        # 1. A fresh path has no file-local start; the production guards and playlist identity
        #    properties are readable inside the hook.
        fields, restart = self.load_and_restart(
            lambda hook: self.hook_and_continue(hook, set_start="4.5", with_playlist_id=True),
            "loadfile", str(self.media))
        self.assertEqual(fields["start"], "none")
        self.assertIsNotNone(fields["playlist-playing-pos"], "playlist-playing-pos unavailable")
        self.assertIsNotNone(fields["playlist-id"], "playlist/<pos>/id unavailable")
        self.assertAlmostEqual(restart, 4.5, delta=0.01)

        # 2. mpv's own watch-later write lands in an uppercase MD5 file holding start=.
        self.mpv.command("write-watch-later-config")
        files = {path.name: path for path in self.watch_later.iterdir()}
        name = hashlib.md5(str(self.media).encode()).hexdigest().upper()
        self.assertIn(name, files, f"no watch-later file for {name}: {sorted(files)}")
        self.assertEqual(name, name.upper())
        self.assertEqual(len(name), 32)
        saved = float(next(line.split("=", 1)[1] for line in
                           files[name].read_text().splitlines() if line.startswith("start=")))
        self.assertAlmostEqual(saved, 4.5, delta=0.01)

        # 3. Reopening the same path: mpv's native resume already picked the saved position, so
        #    the file-local start is not "none" and the fallback must not touch it.
        fields, restart = self.load_and_restart(
            lambda hook: self.hook_and_continue(hook), "loadfile", str(self.media))
        self.assertNotEqual(fields["start"], "none")
        self.assertAlmostEqual(restart, saved, delta=0.01)

        # 4. The file moved to another directory: no native start; a hook-set start lands the
        #    first restart there (stands in for the verified Swift fingerprint borrow).
        self.media.rename(self.moved)
        fields, restart = self.load_and_restart(
            lambda hook: self.hook_and_continue(hook, set_start="4.5"),
            "loadfile", str(self.moved))
        self.assertEqual(fields["start"], "none")
        self.assertAlmostEqual(restart, 4.5, delta=0.01)

        # 5. An unmatched file on the same handle sees start=none and plays from the beginning:
        #    nothing from the moved file leaks.
        fields, restart = self.load_and_restart(
            lambda hook: self.hook_and_continue(hook), "loadfile", str(self.other))
        self.assertEqual(fields["start"], "none")
        self.assertAlmostEqual(restart, 0.0, delta=0.01)

        # 6. An explicit start must not be overridden: on a fresh handle configured with global
        #    start=3 the hook sees the user's value, not a borrowed position.
        other_mpv = self._make_mpv(start="3")
        try:
            saved_mpv, self.mpv = self.mpv, other_mpv
            fields, restart = self.load_and_restart(
                lambda hook: self.hook_and_continue(hook), "loadfile", str(self.moved))
        finally:
            self.mpv = saved_mpv
            other_mpv.destroy()
        self.assertEqual(fields["start"], "3")
        self.assertAlmostEqual(restart, 3.0, delta=0.01)

    @classmethod
    def _make_mpv(cls, start=None):
        mpv = Mpv()
        for name, value in [("config", "no"), ("vo", "null"), ("ao", "null"), ("pause", "yes"),
                            ("watch-later-directory", str(cls.watch_later)),
                            ("resume-playback", "yes")]:
            mpv.option(name, value)
        if start is not None:
            mpv.option("start", start)
        assert mpv.lib.mpv_hook_add(mpv.handle, 0, b"on_preloaded", 0) >= 0
        assert mpv.lib.mpv_initialize(mpv.handle) >= 0
        return mpv


if __name__ == "__main__":
    unittest.main()
