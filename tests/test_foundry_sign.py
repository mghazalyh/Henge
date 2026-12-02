import importlib.util
import pathlib
import unittest
import tempfile
import zipfile
import stat
spec=importlib.util.spec_from_file_location("foundry_sign",pathlib.Path(__file__).parents[1]/"tools/sign-foundry.py")
sign=importlib.util.module_from_spec(spec)
spec.loader.exec_module(sign)

class Match(unittest.TestCase):
    def test_exact(self):
        self.assertTrue(sign.allows("TEAM.com.henge.app","TEAM.com.henge.app"))
        self.assertFalse(sign.allows("TEAM.com.henge.app","TEAM.com.henge.app.JITHelper"))
        self.assertFalse(sign.allows("TEAM.app.date2513.meerkat9435","TEAM.com.henge.app"))
    def test_wildcard(self):
        self.assertTrue(sign.allows("TEAM.com.henge.*","TEAM.com.henge.app.JITHelper"))
        self.assertFalse(sign.allows("TEAM.com.henge.*","OTHER.com.henge.app"))
        self.assertFalse(sign.allows("TEAM.*.app","TEAM.com.henge.app"))
        self.assertFalse(sign.allows("TEAM.*.*","TEAM.com.henge.app"))
class Archive(unittest.TestCase):
    def test_valid_payload(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=pathlib.Path(tmp)/"test.ipa"
            with zipfile.ZipFile(p,"w") as z: z.writestr("Payload/Henge.app/Info.plist",b"test")
            sign.checked_zip(p)
    def test_traversal(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=pathlib.Path(tmp)/"test.ipa"
            with zipfile.ZipFile(p,"w") as z: z.writestr("Payload/../escape",b"bad")
            with self.assertRaises(ValueError): sign.checked_zip(p)
    def test_symlink_ancestor(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=pathlib.Path(tmp)/"test.ipa"
            link=zipfile.ZipInfo("Payload/Henge.app/link")
            link.create_system=3
            link.external_attr=(stat.S_IFLNK|0o777)<<16
            with zipfile.ZipFile(p,"w") as z:
                z.writestr(link,"inside")
                z.writestr("Payload/Henge.app/link/child",b"bad")
            with self.assertRaises(ValueError): sign.checked_zip(p)
if __name__=="__main__": unittest.main()
