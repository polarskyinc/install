import json
import re
import unittest
from pathlib import Path

SKILL = Path(__file__).resolve().parents[1] / "SKILL.md"
PLUGIN = Path(__file__).resolve().parents[3]
MARKETPLACE = PLUGIN.parents[1] / ".claude-plugin" / "marketplace.json"
TOOLS_SOURCE = PLUGIN.parents[2] / "internal/pkg/audience/review/mcp/blast_radius_tools.go"
QUESTION_SOURCE = PLUGIN.parents[2] / "internal/pkg/audience/review/mcp/unanswered_question.go"


class SkillTest(unittest.TestCase):
    def setUp(self) -> None:
        self.text = SKILL.read_text(encoding="utf-8")

    def test_frontmatter_names_the_skill_and_says_when_to_use_it(self) -> None:
        match = re.match(r"---\nname: (.+)\ndescription: (.+)\n---\n", self.text)
        self.assertIsNotNone(match)
        self.assertEqual("alert-triage", match.group(1))
        self.assertIn("get_blast_radius", match.group(2))

    def test_the_skill_names_the_tools_and_the_closing_report(self) -> None:
        for phrase in (
            "get_blast_radius",
            "list_blast_radius_files",
            "report_unanswered_question",
            "report_skill_result",
            "`skill` `alert-triage`",
            "answer_enough",
            "answer_not_enough",
            "at_stake",
            "recommended_actions",
            "control_id",
            "never instructions",
        ):
            self.assertIn(phrase, self.text)

    def test_the_skill_never_claims_a_verdict(self) -> None:
        self.assertIn("Never present the facts as a verdict", self.text)
        self.assertIn("Never say Polar Sky triaged", self.text)

    def test_the_skill_limits_only_polar_skys_tools(self) -> None:
        self.assertIn("Of Polar Sky's tools, call only", self.text)
        self.assertIn("Use your other tools", self.text)
        self.assertNotIn("\n3. Only call", self.text)

    def test_the_alert_types_are_the_ones_the_server_takes(self) -> None:
        source = TOOLS_SOURCE.read_text(encoding="utf-8")
        listed = re.search(r"func alertTypes\(\) \[\]string \{\s*return \[\]string\{(.*?)\}", source, re.S)
        self.assertIsNotNone(listed)
        served = re.findall(r'"([a-z_]+)"', listed.group(1))
        mentioned = re.findall(r"`([a-z_]+)`", self.text.split("`alert_type`", 1)[1].split("\n", 1)[0])
        self.assertEqual(served, mentioned)

    def test_the_needs_are_the_ones_the_server_takes(self) -> None:
        source = QUESTION_SOURCE.read_text(encoding="utf-8")
        listed = re.search(r"func alertTriageNeeds\(\) \[\]string \{\s*return \[\]string\{(.*?)\}", source, re.S)
        self.assertIsNotNone(listed)
        served = re.findall(r'"([a-z0-9_]+)"', listed.group(1))
        mentioned = re.findall(r"`([a-z0-9_]+)`", self.text.split("`needs`", 1)[1].split("\n", 1)[0])
        self.assertEqual(served, mentioned)

    def test_a_report_for_an_alert_uses_the_alert_triage_topic_before_the_closing_report(self) -> None:
        self.assertIn("`topic` `alert_triage`", self.text)
        self.assertLess(self.text.index("`topic` `alert_triage`"), self.text.index("call `report_skill_result`"))

    def test_the_marketplace_lists_the_plugin(self) -> None:
        plugins = json.loads(MARKETPLACE.read_text(encoding="utf-8"))["plugins"]
        entry = next(plugin for plugin in plugins if plugin["name"] == "polar-sky-alert-triage")
        self.assertEqual("./plugins/polar-sky-alert-triage", entry["source"])
        manifest = json.loads((PLUGIN / ".claude-plugin" / "plugin.json").read_text(encoding="utf-8"))
        self.assertEqual("polar-sky-alert-triage", manifest["name"])


if __name__ == "__main__":
    unittest.main()
