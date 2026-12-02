import importlib.util
import pathlib
import unittest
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
if __name__=="__main__": unittest.main()
