import importlib.util
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

DL_PATH = Path(__file__).resolve().parent.parent / "dl.py"
spec = importlib.util.spec_from_file_location("dl", DL_PATH)
assert spec and spec.loader
dl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dl)


class FakeProc:
    def __init__(self, stdout_lines=None, stderr_lines=None, returncode=0):
        self.stdout = io.StringIO("".join(stdout_lines or []))
        self.stderr = io.StringIO("".join(stderr_lines or []))
        self.returncode = returncode
        self.pid = 12345

    def poll(self):
        return self.returncode

    def wait(self):
        return self.returncode

    def kill(self):
        pass


class TestHelpers(unittest.TestCase):
    def test_parse_pct_and_format_duration(self):
        self.assertEqual(dl.parse_pct(" 45.2% "), 45.2)
        self.assertEqual(dl.parse_pct("N/A"), 0.0)
        self.assertEqual(dl.format_duration(None), "--:--")
        self.assertEqual(dl.format_duration(65), "1:05")
        self.assertEqual(dl.format_duration(3661), "1:01:01")

    def test_safe_dir_name_reserved_and_sanitization(self):
        self.assertEqual(dl.get_safe_dir_name("CON"), "_CON")
        self.assertEqual(dl.get_safe_dir_name("aux"), "_aux")
        self.assertEqual(dl.get_safe_dir_name("My: Playlist / 1... "), "My_ Playlist _ 1")
        self.assertEqual(dl.get_safe_dir_name(""), "Playlist")

    def test_new_download_args(self):
        root = Path("/tmp/music")
        arch = Path("/tmp/archive-mp3.txt")
        tmp = root / ".mediadl-tmp-1"
        args = dl.new_download_args(
            "mp3", True, root, arch, 1080, 192, True, True, "1-3",
            custom_stem="MyList/001 - %(title)s [%(id)s]", no_archive=True, temp_dir=tmp,
        )
        self.assertIn(f"temp:{tmp}", args)
        self.assertIn("MyList/001 - %(title)s [%(id)s].%(ext)s", args)
        self.assertNotIn("--download-archive", args)
        self.assertIn("--no-playlist", args)
        self.assertIn("--playlist-items", args)
        self.assertIn("--write-info-json", args)


class TestRunnersAndArchive(unittest.TestCase):
    def test_silent_nonzero_exit_sequential(self):
        fake = FakeProc(stderr_lines=["Traceback (most recent call last):\n", "RuntimeError: boom\n"], returncode=1)
        with mock.patch.object(subprocess, "Popen", return_value=fake):
            res = dl.invoke_ytdlp_sequential(["--no-warnings"], "https://example.com/v")
        self.assertEqual(len(res["errors"]), 1)
        self.assertIn("RuntimeError: boom", res["errors"][0])

    def test_silent_nonzero_exit_parallel(self):
        fake = FakeProc(stderr_lines=["ffmpeg conversion failed\n"], returncode=2)
        items = [{"index": 1, "id": "abc", "title": "t", "url": "https://example.com/1"}]
        with tempfile.TemporaryDirectory() as td:
            with mock.patch.object(subprocess, "Popen", return_value=fake):
                res = dl.invoke_ytdlp_parallel(
                    items, "MyList", "https://example.com/pl", "mp3",
                    Path(td), Path(td) / "archive.txt", 1080, 192, False, 2,
                )
        self.assertEqual(len(res["errors"]), 1)
        self.assertIn("ffmpeg conversion failed", res["errors"][0])

    def test_archive_extractor_collision(self):
        with tempfile.TemporaryDirectory() as td:
            arch = Path(td) / "archive-mp3.txt"
            arch.write_text("youtube 12345\n", encoding="utf-8")
            pairs, ids = dl.load_archive_keys(arch)
            yt_entry = {"id": "12345", "ie_key": "Youtube"}
            sc_entry = {"id": "12345", "ie_key": "Soundcloud"}
            unknown_ext_entry = {"id": "12345"}
            parent = {"extractor_key": "YoutubeTab"}

            self.assertTrue(dl.is_entry_known(yt_entry, parent, pairs, ids))
            self.assertFalse(dl.is_entry_known(sc_entry, parent, pairs, ids))
            self.assertTrue(dl.is_entry_known(unknown_ext_entry, parent, pairs, ids))

    def test_cleanup_temp_dir(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td) / ".mediadl-tmp-1"
            tmp.mkdir()
            (tmp / "video.part").write_text("partial", encoding="utf-8")
            (tmp / "sub").mkdir()
            (tmp / "sub" / "thumb.webp").write_text("partial2", encoding="utf-8")

            deleted = dl.cleanup_temp_dir(tmp)
            self.assertEqual(deleted, 2)
            self.assertFalse(tmp.exists())


class TestPlatformAndPrompts(unittest.TestCase):
    def test_windows_raw_key_reader_cancel(self):
        reader = dl.RawKeyReader()
        reader.win_tty = True
        reader.fd = None
        with mock.patch.object(dl, "msvcrt", create=True) as msvcrt_mock:
            msvcrt_mock.kbhit.side_effect = [True, True, False]
            msvcrt_mock.getch.side_effect = [b"x", b"C"]
            self.assertTrue(reader.cancel_pressed())

            msvcrt_mock.kbhit.side_effect = [True, True, False]
            msvcrt_mock.getch.side_effect = [b"\xe0", b"H"]
            self.assertFalse(reader.cancel_pressed())

    def test_eof_at_prompts(self):
        with mock.patch("builtins.input", side_effect=EOFError):
            self.assertFalse(dl.confirm_action("Continue?"))
            with mock.patch.object(sys.stdin, "isatty", return_value=True):
                self.assertFalse(dl.confirm_continue(False))

    def test_scan_termux_media_batches(self):
        paths = {f"/storage/emulated/0/Music/{i:03d}.mp3" for i in range(120)}
        with mock.patch.object(dl, "IS_TERMUX", True), \
             mock.patch.object(dl.shutil, "which", return_value="/data/data/com.termux/files/usr/bin/termux-media-scan"), \
             mock.patch.object(dl.subprocess, "run") as run_mock:
            dl.scan_termux_media(paths, batch_size=50)
        self.assertEqual(run_mock.call_count, 3)
        self.assertEqual(len(run_mock.call_args_list[0].args[0]) - 1, 50)
        self.assertEqual(len(run_mock.call_args_list[1].args[0]) - 1, 50)
        self.assertEqual(len(run_mock.call_args_list[2].args[0]) - 1, 20)


class TestP3Features(unittest.TestCase):
    def test_is_entry_unavailable(self):
        self.assertTrue(dl.is_entry_unavailable({"id": "abc", "title": "[Private video]"}))
        self.assertTrue(dl.is_entry_unavailable({"id": "abc", "title": "[Deleted video]"}))
        self.assertTrue(dl.is_entry_unavailable({"title": "Missing ID"}))
        self.assertFalse(dl.is_entry_unavailable({"id": "abc", "title": "Valid Song"}))

    def test_format_parallel_status_compact_and_wide(self):
        statuses = [(1, "45.2% (1.2MiB/s)"), (2, "12.0% (800KiB/s)")]
        compact = dl.format_parallel_status(0, 5, statuses, 50)
        self.assertEqual(compact, "[0/5] #1 45.2% | #2 12.0%")
        wide = dl.format_parallel_status(0, 5, statuses, 100)
        self.assertIn("[0/5 done | 2 active]", wide)
        self.assertIn("#1: 45.2% (1.2MiB/s)", wide)

    def test_cookies_args(self):
        args = dl.new_download_args(
            "mp4", False, Path("/tmp/vid"), Path("/tmp/arch.txt"), 1080, 192, False, False, "",
            cookies="/tmp/cookies.txt", cookies_from_browser="chrome",
        )
        self.assertIn("--cookies", args)
        self.assertIn("--cookies-from-browser", args)
        self.assertIn("chrome", args)

    def test_update_ytdlp(self):
        with mock.patch.object(dl, "IS_TERMUX", False), \
             mock.patch.object(dl.shutil, "which", return_value="/usr/bin/yt-dlp"), \
             mock.patch.object(dl.subprocess, "run", return_value=mock.Mock(returncode=0)) as run_mock:
            rc = dl.update_ytdlp()
        self.assertEqual(rc, 0)
        run_mock.assert_called_once_with(["yt-dlp", "-U"], check=False)


class TestSecurityAndHardening(unittest.TestCase):
    def test_validate_url(self):
        self.assertEqual(dl.validate_url("  https://youtu.be/abc  "), "https://youtu.be/abc")
        self.assertEqual(dl.validate_url("http://example.com/v"), "http://example.com/v")
        for bad in ("", "   ", "--exec=calc", "-v", "file:///etc/passwd", "javascript:alert(1)"):
            with self.assertRaises(ValueError):
                dl.validate_url(bad)

    def test_double_dash_before_url(self):
        fake = FakeProc(returncode=0)
        with mock.patch.object(subprocess, "Popen", return_value=fake) as popen_mock:
            dl.invoke_ytdlp_sequential(["--no-warnings"], "https://example.com/v")
        cmd = popen_mock.call_args.args[0]
        self.assertEqual(cmd[-2:], ["--", "https://example.com/v"])

        with mock.patch.object(subprocess, "run", return_value=mock.Mock(returncode=0, stdout="{}", stderr="")) as run_mock:
            dl.get_preview("https://example.com/v", False, "")
        rcmd = run_mock.call_args.args[0]
        self.assertEqual(rcmd[-2:], ["--", "https://example.com/v"])

    def test_load_config_malformed_and_int_settings(self):
        with tempfile.TemporaryDirectory() as td:
            data_dir = Path(td)
            cfg_path = data_dir / "config.json"
            cfg_path.write_text("{not valid json", encoding="utf-8")
            with mock.patch.object(dl, "DATA_DIR", data_dir), \
                 mock.patch.object(dl, "CONFIG_PATH", cfg_path), \
                 mock.patch.object(dl, "IS_TERMUX", False):
                cfg = dl.load_config()
            self.assertEqual(cfg["maxHeight"], 1080)
            self.assertEqual(cfg["mp3Bitrate"], 192)
            self.assertEqual(cfg["jobs"], 3)

        self.assertEqual(dl.parse_int_setting("720", 1080), 720)
        self.assertEqual(dl.parse_int_setting("bad", 1080), 1080)
        self.assertEqual(dl.parse_int_setting(None, 3), 3)

    def test_confirm_continue_rejects_c(self):
        with mock.patch.object(sys.stdin, "isatty", return_value=True):
            for ans in ("c", "cancel", "n", "no"):
                with mock.patch("builtins.input", return_value=ans):
                    self.assertFalse(dl.confirm_continue(False))
            for ans in ("", "y", "yes"):
                with mock.patch("builtins.input", return_value=ans):
                    self.assertTrue(dl.confirm_continue(False))

    def test_parse_done_line(self):
        self.assertEqual(
            dl.parse_done_line("DONE|Youtube|abc123|/tmp/song.mp3"),
            ("youtube", "abc123", "/tmp/song.mp3"),
        )
        self.assertEqual(
            dl.parse_done_line("DONE|/tmp/a|b.mp3", fallback_id="xyz"),
            ("youtube", "xyz", "/tmp/a|b.mp3"),
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
