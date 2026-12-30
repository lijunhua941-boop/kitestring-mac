import csv
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'scripts/prepare_dictation_payload.py'


class PayloadTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve() / 'runtime'
        self.site = self.root / 'python/lib/python3.11/site-packages'
        self.info = self.site / 'numpy-0.dist-info'
        self.bin = self.root / 'python/bin'
        self.module = self.site / 'sherpa_onnx'
        for d in (self.info, self.bin, self.root / 'bin', self.module / '__pycache__'):
            d.mkdir(parents=True, exist_ok=True)
        (self.root / 'bin/kite-dictation').touch()
        (self.module / '__init__.py').write_text('pass\n')
        (self.module / '__pycache__/__init__.cpython-311.pyc').write_bytes(b'test')
        (self.info / 'direct_url.json').write_text('{}')
        (self.bin / 'f2py').write_text('#!/temporary/python\n')
        (self.bin / 'python3').touch()
        (self.info / 'RECORD').write_text(
            '../../../bin/f2py,,\nnumpy-0.dist-info/direct_url.json,,\n'
            'sherpa_onnx/__pycache__/__init__.cpython-311.pyc,,\nsherpa_onnx/__init__.py,,5\n'
        )

    def prepare(self):
        return subprocess.run([sys.executable, '-I', str(SCRIPT), str(self.root)],
                              capture_output=True)

    def test_cleanup_preserves_sources_and_package_record(self):
        for _ in range(2):
            self.assertEqual(self.prepare().returncode, 0)
            self.assertEqual((self.module / '__init__.py').read_text(), 'pass\n')
            self.assertTrue((self.bin / 'python3').is_file())
            self.assertFalse((self.bin / 'f2py').exists())
            self.assertFalse((self.info / 'direct_url.json').exists())
            self.assertFalse((self.module / '__pycache__').exists())
            with (self.info / 'RECORD').open(newline='') as file:
                self.assertEqual(list(csv.reader(file)), [['sherpa_onnx/__init__.py', '', '5']])

    def test_missing_source_is_rejected_before_changes(self):
        (self.module / '__init__.py').unlink()
        self.assertNotEqual(self.prepare().returncode, 0)
        self.assertTrue((self.bin / 'f2py').is_file())

    def test_external_binary_directory_is_not_modified(self):
        outside = self.root.parent / 'outside'
        self.bin.rename(outside)
        self.bin.symlink_to(outside, target_is_directory=True)
        self.assertNotEqual(self.prepare().returncode, 0)
        self.assertTrue((outside / 'f2py').exists())


if __name__ == '__main__':
    unittest.main()
