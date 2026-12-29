"""Testes da trava de major, sem rede: python3 -m unittest discover -s script/tests"""

import importlib.util
import sys
import unittest
import urllib.error
from datetime import date
from pathlib import Path
from unittest import mock

SCRIPT_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(SCRIPT_DIR))

import major_hold  # noqa: E402

spec = importlib.util.spec_from_file_location("notify_major_hold", SCRIPT_DIR / "notify-major-hold.py")
notify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(notify)

KEY = "BETTERLEAKS_VERSION"
HISTORY = {
    "1.9.0": date(2026, 11, 1),
    "1.10.1": date(2026, 12, 1),
    "2.0.0": date(2026, 12, 10),
    "2.0.1": date(2026, 12, 11),
    "1.10.2": date(2026, 12, 20),
}


def hold(today, current="1.10.1", latest="2.0.1", history=None, key=KEY):
  version, waiting = major_hold.apply_hold(key, current, latest, HISTORY if history is None else history, today)
  return version, [item["major"] for item in waiting]


class VersionTest(unittest.TestCase):
  def test_new_major_is_relative_to_versions_env(self):
    self.assertTrue(major_hold.is_new_major("1.10.1", "2.0.0"))
    self.assertTrue(major_hold.is_new_major("1.10.1", "2.0.1"))
    self.assertFalse(major_hold.is_new_major("2.0.0", "2.0.1"))
    self.assertFalse(major_hold.is_new_major("2.0.0", "1.10.2"))

  def test_four_part_and_invalid_versions(self):
    self.assertTrue(major_hold.is_new_major("8.5.0.16571", "9.0.0.17000"))
    self.assertFalse(major_hold.is_new_major("8.5.0.16571", "8.6.0.16600"))
    self.assertFalse(major_hold.is_new_major(None, "2.0.0"))
    self.assertIsNone(major_hold.version_key("2.0.0-rc1"))


class ApplyHoldTest(unittest.TestCase):
  def test_waits_and_keeps_updating_the_current_major(self):
    self.assertEqual(hold(date(2026, 12, 12)), ("1.10.2", [2]))

  def test_patch_of_the_new_major_does_not_restart_the_clock(self):
    self.assertEqual(hold(date(2026, 12, 30)), ("1.10.2", [2]))
    self.assertEqual(hold(date(2026, 12, 31)), ("2.0.1", []))

  def test_nothing_new_in_the_current_major(self):
    self.assertEqual(hold(date(2026, 12, 12), current="1.10.2"), ("1.10.2", [2]))

  def test_unknown_date_never_enters_by_itself(self):
    self.assertEqual(hold(date(2030, 1, 1), history={}), ("1.10.1", [2]))
    self.assertEqual(hold(date(2030, 1, 1), history={"1.10.3": None, "2.0.0": None}), ("1.10.3", [2]))

  def test_each_major_has_its_own_clock(self):
    history = {"1.10.2": date(2026, 12, 18), "2.0.0": date(2027, 1, 5), "2.0.1": date(2027, 1, 8), "3.0.0": date(2027, 1, 12)}
    self.assertEqual(hold(date(2027, 1, 26), latest="3.0.0", history=history), ("2.0.1", [3]))

  def test_gcloud_is_not_held(self):
    today = date(2027, 1, 5)
    self.assertEqual(hold(today, "596.0.2", "597.0.0", {"597.0.0": today}, "GCLOUD_VERSION"), ("597.0.0", []))
    self.assertEqual(hold(today, "596.0.2", "597.0.0", {}, "GCLOUD_VERSION"), ("597.0.0", []))

  def test_version_above_the_announced_one_is_ignored(self):
    history = {**HISTORY, "2.1.0": date(2026, 12, 12), "3.0.0": date(2026, 12, 1)}
    self.assertEqual(hold(date(2027, 1, 30), history=history), ("2.0.1", []))

  def test_hold_per_tool(self):
    with mock.patch.dict(major_hold.HOLD_DAYS_BY_TOOL, {KEY: 0}):
      self.assertEqual(hold(date(2026, 12, 10)), ("2.0.1", []))
      self.assertEqual(hold(date(2026, 12, 10), history={}), ("2.0.1", []))
    with mock.patch.dict(major_hold.HOLD_DAYS_BY_TOOL, {KEY: 60}):
      self.assertEqual(hold(date(2027, 1, 15)), ("1.10.2", [2]))


class FakeApi:
  """Guarda as issues em memória e registra as escritas."""

  def __init__(self):
    self.issues, self.writes, self.labels = [], [], set()

  def __call__(self, method, path, payload=None):
    if method == "GET":
      return self.issues

    if path == "/labels":
      if payload["name"] in self.labels:
        raise urllib.error.HTTPError(path, 422, "already_exists", None, None)

      self.labels.add(payload["name"])
      return payload

    self.writes.append((method, path))

    if path == "/issues":
      assert set(payload["labels"]) <= self.labels, "label must exist before the issue"
      self.issues.append({"number": len(self.issues) + 1, "state": "open", **payload})
      return self.issues[-1]

    if method == "PATCH":
      self.issues[int(path.split("/")[2]) - 1].update(payload)

    return None


class IssuesTest(unittest.TestCase):
  def setUp(self):
    self.api = FakeApi()

  def sync(self, *majors, latest="0.1", current="1.10.2"):
    waiting = [{"major": m, "latest": f"{m}.{latest}", "released": "2026-12-10", "allowed_on": "2026-12-31"} for m in majors]
    self.api.writes.clear()

    with mock.patch("builtins.print"):
      notify.sync_issues({KEY: waiting} if waiting else {}, {KEY: current}, self.api, "someone")

    return list(self.api.writes)

  def test_life_cycle(self):
    self.assertEqual(self.sync(2), [("POST", "/issues")])
    self.assertEqual(self.api.issues[0]["assignees"], ["someone"])
    self.assertIn("2.0.1", self.api.issues[0]["body"])
    self.assertEqual(self.sync(2), [])
    self.assertEqual(self.sync(2, latest="0.2"), [("PATCH", "/issues/1")])
    self.assertEqual(self.sync(current="2.0.2"), [("POST", "/issues/1/comments"), ("PATCH", "/issues/1")])
    self.assertEqual(self.api.issues[0]["state"], "closed")
    self.assertEqual(self.sync(), [])

  def test_closed_by_the_maintainer_only_returns_with_another_major(self):
    self.sync(2)
    self.api.issues[0]["state"] = "closed"
    self.assertEqual(self.sync(2, latest="0.5"), [])
    self.assertEqual(self.sync(2, 3), [("POST", "/issues")])

  def test_label_error_is_not_hidden(self):
    def denied(method, path, payload=None):
      if method == "GET":
        return []

      raise urllib.error.HTTPError(path, 403, "forbidden", None, None)

    with self.assertRaises(urllib.error.HTTPError):
      notify.sync_issues({KEY: [{"major": 2, "latest": "2.0.1", "released": None, "allowed_on": None}]}, {}, denied)


if __name__ == "__main__":
  unittest.main()
