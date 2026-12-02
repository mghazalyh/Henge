import importlib.util
import json
import pathlib
import plistlib
import tempfile
import unittest
import zipfile

path = pathlib.Path(__file__).resolve().parents[1] / "ios/Henge/Resources/workshop.py"
spec = importlib.util.spec_from_file_location("workshop", path)
w = importlib.util.module_from_spec(spec)
spec.loader.exec_module(w)

class WorkshopTests(unittest.TestCase):
    def test_tools_and_exit_status(self):
        with tempfile.TemporaryDirectory() as d:
            root = pathlib.Path(d).resolve()
            a = w.Agent("test-key", root, root, lambda *args: None)
            a.tool("write_file", {"path": "src/main.c", "content": "int main(void){return 0;}"})
            self.assertIn("main", a.tool("read_file", {"path": "src/main.c"}))
            self.assertEqual(json.loads(a.tool("run", {"command": "exit 7"}))["exit_code"], 7)
            with self.assertRaises(ValueError):
                a.tool("read_file", {"path": "../outside"})
    def test_ipa_structure(self):
        with tempfile.TemporaryDirectory() as d:
            root = pathlib.Path(d)
            ipa = root / "test.ipa"
            with zipfile.ZipFile(ipa, "w") as z:
                z.writestr("Payload/Test.app/Info.plist", plistlib.dumps({"CFBundleExecutable":"Test","CFBundleIdentifier":"test.app"}))
                z.writestr("Payload/Test.app/Test", b"\xcf\xfa\xed\xfe")
            self.assertEqual(w.validate_ipa(ipa), "test.app")
            a = w.Agent("test-key", root.resolve(), root, lambda *args: None)
            a.tool("export_ipa", {"path":"test.ipa"})
            self.assertTrue((root / "Application.ipa").exists())
    def test_agent_loop(self):
        with tempfile.TemporaryDirectory() as d:
            root = pathlib.Path(d).resolve()
            a = w.Agent("test-key", root, root, lambda *args: None)
            responses = iter([{"content":None,"tool_calls":[{"id":"one","function":{"name":"run","arguments":json.dumps({"command":"printf hello"})}}]}, {"content":"done"}])
            a.invoke = lambda messages: next(responses)
            self.assertEqual(a.run("test", False), "done")
            a.invoke = lambda messages: {"content":"done"}
            with self.assertRaises(RuntimeError):
                a.run("test", True)

if __name__ == "__main__":
    unittest.main()
