"""Offline checks for the build cache and translation maintenance commands."""
import os
import plistlib
import runpy
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"


class MaintenanceScripts(unittest.TestCase):
    def test_cache_scope(self):
        candidates = runpy.run_path(str(SCRIPTS / "clean-build.py"))["candidates"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            build = root / ".build"
            for name in ("Old", "Debug", "Foreign", "Recent"):
                folder = build / name
                cache = folder / "Index.noindex"
                cache.mkdir(parents=True)
                project = "Other" if name == "Foreign" else "LEODeck"
                info = folder / "info.plist"
                info.write_bytes(plistlib.dumps({"WorkspacePath": str(root / (project + ".xcodeproj"))}))
                os.utime(info, (1, 1))
                if name != "Recent":
                    os.utime(cache, (1, 1))
            products = build / "Old/Build/Products"
            products.mkdir(parents=True)
            os.utime(products, (1, 1))
            (build / "Old/ModuleCache.noindex").symlink_to(products)
            (build / "Alias").symlink_to(build / "Old")
            self.assertEqual(list(candidates(root, 10)), [build / "Old/Index.noindex"])

    def test_localization(self):
        checks = runpy.run_path(str(SCRIPTS / "check-translations.py"))
        key = checks["literal_key"](r'打开 \(name ?? "默认")：\(count)"', 0)
        self.assertEqual(key, "打开 {1}：{2}")
        valid = (key, "{2} in {1}")
        self.assertEqual(checks["checked_table"]([valid]), dict([valid]))
        for pairs in ([valid, valid], [(key, " ")], [(key, "{1}")]):
            with self.assertRaises(SystemExit):
                checks["checked_table"](pairs)


if __name__ == "__main__":
    unittest.main()
