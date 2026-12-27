"""Offline installer checks in a disposable application tree. No real app is opened."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import uuid

RESOURCES = Path(__file__).resolve().parents[1] / 'Resources'


def executable(path, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('#!/bin/zsh\nset -eu\n' + body + '\n')
    path.chmod(0o700)


class UpdateRecoveryTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='Shiori recovery ')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.support = self.root / 'Application Support' / 'Shiori'
        self.transaction = self.support / 'Updates' / str(uuid.uuid4()).upper()
        self.transaction.mkdir(parents=True)
        (self.transaction / 'update.zip').touch()
        self.other = self.support / 'Updates' / str(uuid.uuid4()).upper() / 'update.zip'
        self.other.parent.mkdir()
        self.other.write_text('another transaction')
        self.new = self.transaction / 'unpacked/Shiori-2.0.0/Shiori.app'
        self.app = self.root / 'Applications/Shiori.app'
        self.app.mkdir(parents=True)
        (self.app / 'previous').touch()
        self.error = self.support / 'UpdateError.txt'
        self.receipt = self.transaction / 'launch.pid'
        self.script = self.root / 'apply_update.sh'
        # Substitute OS integration only in this copy, leaving all filesystem
        # moves, PID checks, acknowledgment checks and rollback code intact.
        script = (RESOURCES / 'apply_update.sh').read_text()
        script = script.replace('/usr/bin/open', '"$TEST_ROOT/reopen"')
        script = script.replace('/usr/bin/codesign', '"$TEST_ROOT/verify"')
        script = script.replace('sleep 0.25', 'sleep 0.01').replace('sleep 1\n', 'sleep 0.2\n')
        self.script.write_text(script)
        executable(self.root / 'reopen', '[[ -f "$1/previous" ]]\ntouch "$TEST_ROOT/reopened"')
        executable(self.root / 'verify', '[[ -x "$4/Contents/MacOS/Shiori" ]]')
        self.binary = self.new / 'Contents/MacOS/Shiori'
        self.confirm = ('[[ "$1" == --shiori-update && "$2" == "$TEST_ID" ]]\n'
                        'print -r -- "$$" > "$TEST_RECEIPT"\n')

    def invoke(self, body, old_pid=None):
        executable(self.binary, body)
        if old_pid is None:
            exited = subprocess.Popen(['/usr/bin/true'])
            exited.wait()
            old_pid = exited.pid
        result = subprocess.run(['/bin/zsh', self.script, str(old_pid), self.new, self.app, self.support],
                                env=dict(os.environ, TEST_ROOT=str(self.root), TEST_ID=self.transaction.name,
                                         TEST_RECEIPT=str(self.receipt)),
                                timeout=10, capture_output=True, text=True)
        self.assertFalse(self.transaction.exists(), result)
        self.assertEqual(self.other.read_text(), 'another transaction')
        return result

    def rolled_back(self, body):
        result = self.invoke(body)
        self.assertNotEqual(result.returncode, 0, result)
        self.assertTrue((self.app / 'previous').exists(), result)
        self.assertTrue((self.root / 'reopened').exists(), result)
        self.assertIn('已保留原版本', self.error.read_text())
        self.assertFalse(list(self.app.parent.glob('.shiori-update.*')))

    def test_success_waits_for_pid_and_deletes_backup(self):
        self.error.write_text('earlier failure')
        self.receipt.write_text('stale')
        result = self.invoke('[[ ! -e "$TEST_RECEIPT" ]]\n'
                             'test -f "$TEST_ROOT"/Applications/.shiori-update.*/previous.app/previous\n'
                             + self.confirm + 'exec /bin/sleep 1')
        self.assertEqual(result.returncode, 0, result)
        self.assertTrue((self.app / 'Contents/MacOS/Shiori').is_file())
        self.assertFalse((self.app / 'previous').exists())
        self.assertFalse(list(self.app.parent.glob('.shiori-update.*')))
        self.assertFalse(self.error.exists())

    def test_old_process_stays_open(self):
        self.script.write_text(self.script.read_text().replace('{1..120}', '{1..3}', 1))
        result = self.invoke('exit 1', old_pid=os.getpid())
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('未及时退出', self.error.read_text())
        self.assertTrue((self.app / 'previous').exists())
        self.assertFalse((self.root / 'reopened').exists())

    def test_missing_destination_abandons_only_the_new_download(self):
        self.app = self.app.with_name('missing') / 'Shiori.app'
        result = self.invoke('exit 1')
        self.assertEqual(result.returncode, 65)
        self.assertFalse((self.root / 'reopened').exists())

    def test_running_app_inside_download_is_preserved(self):
        self.new.mkdir(parents=True)
        result = subprocess.run(['/bin/zsh', self.script, str(os.getpid()), self.new, self.new, self.support],
                                timeout=5, capture_output=True)
        self.assertEqual(result.returncode, 65, result)
        self.assertTrue(self.new.is_dir())

    def test_unrelated_directory_never_becomes_a_cleanup_target(self):
        invalid = self.support / 'Updates' / 'other' / 'unpacked/Shiori-2.0.0/Shiori.app'
        invalid.mkdir(parents=True)
        result = subprocess.run(['/bin/zsh', self.script, str(os.getpid()), invalid, self.app, self.support],
                                timeout=5, capture_output=True)
        self.assertEqual(result.returncode, 65, result)
        self.assertTrue(invalid.is_dir())
        self.assertTrue((self.transaction / 'update.zip').is_file())

    def test_failed_signature_preserves_old_app(self):
        executable(self.root / 'verify', 'exit 1')
        self.rolled_back('touch "$TEST_ROOT/should-not-launch"')
        self.assertFalse((self.root / 'should-not-launch').exists())

    def test_process_exits_without_confirmation(self):
        self.rolled_back('exit 1')

    def test_process_crashes_after_confirming(self):
        self.rolled_back(self.confirm + 'sleep 0.06\nexit 1')

    def test_unrelated_receipt_times_out(self):
        self.rolled_back('print "123" > "$TEST_RECEIPT"\nexec /bin/sleep 8')

    def test_rollback_preserves_backup_if_restore_fails(self):
        self.script.write_text('mv() { [[ "$1" != */previous.app ]] && /bin/mv "$@"; }\n'
                               + self.script.read_text())
        result = self.invoke('exit 1')
        self.assertNotEqual(result.returncode, 0)
        backups = list(self.app.parent.glob('.shiori-update.*/previous.app/previous'))
        self.assertEqual(len(backups), 1, result)
        self.assertIn(str(backups[0].parent), self.error.read_text())
        self.assertFalse((self.root / 'reopened').exists())


class OCRRepairTests(unittest.TestCase):
    def test_repair_checks_real_helper_contract_before_reporting_success(self):
        with tempfile.TemporaryDirectory(prefix='Shiori OCR ') as directory:
            root = Path(directory)
            helpers = root / 'Helpers'
            resources = root / 'Resources'
            resources.mkdir()
            script = resources / 'install_ocr.sh'
            script.write_bytes((RESOURCES / script.name).read_bytes())
            ocr = root / 'OCR'
            executable(helpers / 'ShioriUV', 'exit "$UV_RESULT"')
            executable(ocr / 'venv/bin/python',
                       'if [[ "$1" == -B ]]; then\n'
                       '  [[ "$2" == */ocr_worker.py && "$3" == "$SHIORI_OCR_ROOT" && "$4" == --verify-detector ]] || exit 21\n'
                       '  exit "$DETECTOR_RESULT"\n'
                       'fi\ntouch "$SHIORI_OCR_ROOT/checked"\nexit "$SETUP_RESULT"')
            reader = helpers / 'ShioriReader'
            executable(reader, '[[ -e "$SHIORI_OCR_ROOT/checked" ]]\n'
                               '[[ "$1" == "$SHIORI_OCR_ROOT/models/nar-small-81ff4f3" && "$2" == --verify ]]\n'
                               'exit "$TEST_RESULT"')
            marker = ocr / '.reader-verification-failed'
            for uv, setup, reader_code, detector in [(1, 0, 0, 0), (0, 2, 0, 0), (0, 0, 3, 0),
                                                        (0, 0, 0, 4), (0, 0, 0, 0)]:
                if uv or setup or reader_code or detector:
                    marker.unlink(missing_ok=True)
                code = uv or setup or reader_code or detector
                check = subprocess.run(['/bin/zsh', script], capture_output=True, timeout=5, text=True,
                                       env=dict(os.environ, SHIORI_OCR_ROOT=str(ocr), UV_RESULT=str(uv),
                                                SETUP_RESULT=str(setup), TEST_RESULT=str(reader_code),
                                                DETECTOR_RESULT=str(detector)))
                self.assertEqual(check.returncode, code, check)
                self.assertEqual(marker.exists(), code != 0)
                self.assertEqual('本地识字模型已通过验证' in check.stdout, code == 0)


if __name__ == '__main__':
    unittest.main()
