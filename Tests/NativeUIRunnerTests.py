"""Runner control-flow regressions with mock commands; no Swift or native UI runs."""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "test-ui.sh"
TARGETS = [
    "status-panel-tests", "meter-settings-tests", "panel-density-tests", "hover-details-tests",
    "meter-panel-tests", "quota-archive-ui-tests", "historical-quota-ui-tests", "capacity-graphs-ui-tests", "device-history-ui-tests", "top-dock-hover-tests",
    "activity-chart-ui-tests", "account-planning-ui-tests", "cursor-accounts-ui-tests", "usage-tracking-ui-tests",
    "antigravity-accounts-ui-tests", "retained-reset-ui-tests", "burn-hydration-ui-tests",
]


class NativeUIRunnerTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="ai-meter-ui-runner-")
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        for name in ["scripts", "Sources", "Tests", "Resources", "docs", "mock-bin"]:
            (self.root / name).mkdir()
        script = SCRIPT.read_text()
        (self.root / "scripts/test-ui.sh").write_text(script)
        (self.root / "scripts/test-core.sh").write_text((SCRIPT.parent / "test-core.sh").read_text())
        (self.root / "scripts/test-activity-chart-ui.sh").write_text("# synthetic script input\n")
        for name in set(re.findall(r"(?:Sources|Tests)/[A-Za-z]+\.swift", script)):
            (self.root / name).write_text("// synthetic input\n")
        (self.root / "Resources/OpenAI.svg").write_text("synthetic resource")
        (self.root / "docs/model-capabilities.json").write_text("{}")
        self.write_command("sips", "#!/bin/sh\nprintf 'synthetic logo' > .build/OpenAI.png\n")
        self.write_command("xcrun", '''#!/usr/bin/env python3
import os
from pathlib import Path
import sys
args = sys.argv[1:]
if args == ["swiftc", "--version"]:
    print("Synthetic compiler " + os.environ.get("METER_UI_FAKE_VERSION", "1"))
    raise SystemExit(0)
output = Path(args[args.index("-o") + 1])
with Path(".build/native-compiles.txt").open("a") as log:
    log.write(output.name + "\\n")
if output.name == os.environ.get("METER_UI_COMPILE_FAILURE"):
    raise SystemExit(9)
if output.name == "meter-panel-tests" and os.environ.get("METER_UI_MUTATE_SOURCE"):
    with Path("Tests/StatusPanelTests.swift").open("a") as source:
        source.write("// changed during compilation\\n")
output.write_text("#!/bin/sh\\nprintf '%s\\\\n' '" + output.name + "' >> .build/native-runs.txt\\n")
output.chmod(0o755)
''')

    def write_command(self, name, content):
        command = self.root / "mock-bin" / name
        command.write_text(content)
        command.chmod(0o755)

    def run_phase(self, *args, **overrides):
        environment = dict(os.environ, PATH=str(self.root / "mock-bin") + os.pathsep + os.environ["PATH"])
        environment.update(overrides)
        return subprocess.run(["/bin/bash", "scripts/test-ui.sh", *args], cwd=self.root,
                              env=environment, text=True, capture_output=True)

    def compile_only(self):
        result = self.run_phase("--compile-only")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("UI tests have not run", result.stdout)
        self.assertFalse((self.root / ".build/native-runs.txt").exists())

    def assert_rejected(self, **overrides):
        result = self.run_phase("--run-compiled", **overrides)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / ".build/native-runs.txt").exists())

    def test_compile_then_run_complete_order(self):
        self.compile_only()
        compiles = (self.root / ".build/native-compiles.txt").read_text().splitlines()
        self.assertEqual(compiles.count("libMeterCore.a"), 1)
        result = self.run_phase("--run-compiled")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / ".build/native-runs.txt").read_text().splitlines(), TARGETS)
        self.assertEqual((self.root / ".build/native-compiles.txt").read_text().splitlines(), compiles)

    def test_default_runs_complete_order(self):
        result = self.run_phase()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / ".build/native-runs.txt").read_text().splitlines(), TARGETS)

    def test_missing_manifest_never_runs(self):
        self.assert_rejected()

    def test_modified_inputs_never_run(self):
        for relative in ["Sources/StatusPanel.swift", "Tests/StatusPanelTests.swift",
                         "scripts/test-core.sh",
                         "docs/model-capabilities.json", ".build/OpenAI.png",
                         ".build/status-panel-tests"]:
            with self.subTest(relative=relative):
                self.compile_only()
                with (self.root / relative).open("a") as changed:
                    changed.write("\n# changed\n" if relative.endswith(".sh") else "\nchanged\n")
                self.assert_rejected()

    def test_missing_resource_or_binary_never_runs(self):
        for relative in ["docs/model-capabilities.json", ".build/status-panel-tests"]:
            with self.subTest(relative=relative):
                self.compile_only()
                (self.root / relative).unlink()
                self.assert_rejected()
                (self.root / relative).write_text("synthetic replacement")

    def test_compiler_change_never_runs(self):
        self.compile_only()
        self.assert_rejected(METER_UI_FAKE_VERSION="2")

    def test_partial_compilation_invalidates_previous_manifest(self):
        self.compile_only()
        result = self.run_phase("--compile-only", METER_UI_COMPILE_FAILURE="meter-panel-tests")
        self.assertEqual(result.returncode, 9)
        self.assert_rejected()

    def test_failed_shared_core_never_runs_ui(self):
        result = self.run_phase(METER_UI_COMPILE_FAILURE="libMeterCore.a")
        self.assertEqual(result.returncode, 9, result.stderr)
        self.assertFalse((self.root / ".build/native-runs.txt").exists())
        self.assert_rejected()

    def test_source_changed_during_compilation_never_runs(self):
        result = self.run_phase("--compile-only", METER_UI_MUTATE_SOURCE="1")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("changed during compilation", result.stderr)
        self.assert_rejected()
