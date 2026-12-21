"""Exercise the locked cleanup and deploy protocol without a live organization."""

from copy import deepcopy
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / ".github/scripts"))
from review_workloads import LockError, MARKER, Pending, ReviewWorkloads, ready_version


IMAGE = "/org/example/image/preview-42:8_abc1234"
DIGEST = "sha256:" + "a" * 64
DIGEST_IMAGE = f"{IMAGE}@{DIGEST}"


def workload(role):
    return {"name": role, "id": "id-" + role, "version": 4, "tags": {},
            "status": {"ready": True, "readyLatest": True},
            "spec": {"defaultOptions": {"suspend": False},
                     "containers": [{"name": role, "image": IMAGE}]}}


def location(image):
    container = {"image": image, "ready": True, "resources": {"replicas": 1, "replicasReady": 1}}
    active = {"workload": 3, "desiredScale": 1, "ready": True, "containers": {"web": container}}
    return {"name": "west", "status": {
        "ready": True, "deploying": False, "lastProcessedVersion": 4,
        "expectedDeploymentVersion": 3, "desiredScale": 1, "versions": [active]}}


class ReviewTests(unittest.TestCase):
    def setUp(self):
        self.lock = Mock(org="example", app="preview-42")
        self.lock.request.side_effect = self.request
        cli = patch("review_workloads.subprocess.run", side_effect=self.cli)
        self.addCleanup(cli.stop)
        self.run_cli = cli.start()
        self.app = ReviewWorkloads(self.lock)
        self.roles = ["web", "cache"]
        self.rows = {role: workload(role) for role in self.roles}
        self.locations = {"web": [location(IMAGE)], "cache": [location("cache:stable")]}
        self.image_details = {"name": "preview-42:8_abc1234", "digest": DIGEST}
        self.writes = []

    def cli(self, args, **kwargs):
        _, _, operation, role, *flags = args
        self.assertEqual(flags, ["--gvc", "preview-42", "--org", "example", "-o", "json"])
        self.assertEqual(kwargs["timeout"], 20)
        self.assertIn(operation, ["get", "get-deployments"])
        row = self.rows[role] if operation == "get" else {"items": self.locations[role]}
        return Mock(stdout=json.dumps(row), returncode=0)

    def request(self, method, path, body=None):
        if path == IMAGE:
            self.assertEqual(method, "GET")
            if isinstance(self.image_details, Exception):
                raise self.image_details
            return deepcopy(self.image_details)
        role, *tail = path.removeprefix(self.app.path + "/").split("/")
        if tail:
            self.assertEqual(tail, ["deployment"])
            return {"items": self.locations[role]}
        row = self.rows[role]
        if method == "PATCH":
            self.writes.append(role)
            row["version"] += 1
            row["tags"].update(body["tags"])
            row["spec"]["defaultOptions"].update(body["spec"]["defaultOptions"])
        raw = deepcopy(row)
        del raw["status"]["readyLatest"]  # Computed by the CLI only.
        return raw

    def verify(self):
        self.app.verify("west", {"web": "web"}, self.roles, IMAGE)

    def test_regional_overrides_block_before_any_mutation(self):
        for override in ([{"location": "west", "suspend": True}],
                         [{"location": "west", "suspend": False}], None, [None]):
            with self.subTest(override=override), patch.dict(self.rows["cache"]["spec"], localOptions=override):
                with self.assertRaisesRegex(LockError, "regional"):
                    self.app.preflight(self.roles, "stop")
                self.assertFalse(self.writes)
        self.app.preflight(self.roles, "stop")
        self.rows["cache"]["spec"]["localOptions"] = [{"location": "west", "suspend": True}]
        with self.assertRaisesRegex(LockError, "regional"):
            self.app.preflight(self.roles, "resume")
        self.assertEqual(self.writes, self.roles)

    def test_cleanup_to_resume(self):
        self.app.preflight(self.roles, "stop")
        self.app.preflight(self.roles, "stop")
        self.assertEqual(self.writes, self.roles)
        self.assertEqual(self.rows["web"]["tags"][MARKER], "id-web:5")
        self.app.preflight(self.roles, "resume")
        self.app.preflight(self.roles, "check")
        self.assertEqual(self.writes, self.roles * 2)

    def test_manual_stop_is_never_claimed_and_blocks_all_resumes(self):
        self.rows["cache"]["spec"]["defaultOptions"]["suspend"] = True
        self.app.preflight(self.roles, "stop")
        self.assertEqual(self.writes, ["web"])
        with self.assertRaisesRegex(LockError, "cache: suspended"):
            self.app.preflight(self.roles, "resume")
        self.assertEqual(self.writes, ["web"])

    def test_old_or_recreated_workload_is_not_resumed(self):
        self.app.preflight(self.roles, "stop")
        for field, value in (("version", 7), ("id", "replacement")):
            with patch.dict(self.rows["cache"], {field: value}), self.assertRaises(LockError):
                self.app.preflight(self.roles, "resume")
        self.assertEqual(self.writes, self.roles)

    def test_incomplete_inspection_does_not_write(self):
        self.rows["cache"]["spec"]["defaultOptions"].clear()
        with self.assertRaises(LockError):
            self.app.preflight(self.roles, "stop")
        self.assertFalse(self.writes)

    def test_lost_lock_blocks_changes(self):
        self.lock.verify.side_effect = [None, LockError("lost")]
        with self.assertRaisesRegex(LockError, "lost"):
            self.app.preflight(self.roles, "stop")
        self.assertFalse(self.writes)

    def test_readback_drift_blocks_changes(self):
        stale = workload("web")
        self.rows["web"]["version"] += 1
        with self.assertRaises(LockError):
            self.app.transition("web", stale, True)
        self.assertFalse(self.writes)

    def test_deploy_does_not_resume_a_second_time(self):
        self.app.preflight(self.roles, "stop")
        with self.assertRaises(LockError):
            self.app.preflight(self.roles, "check")
        self.assertEqual(self.writes, self.roles)

    def test_cli_must_confirm_latest_for_every_role(self):
        self.rows["cache"]["status"]["readyLatest"] = False
        with self.assertRaisesRegex(Pending, "cache"):
            self.verify()
        self.run_cli.side_effect = None
        self.run_cli.return_value = Mock(returncode=1, stderr="private")
        with self.assertRaisesRegex(Pending, "web: CLI"):
            self.verify()

    def test_ready_dependencies_can_run_their_own_image(self):
        self.verify()
        for items in ([], [location(IMAGE)] * 2):
            self.locations["cache"] = items
            with self.assertRaisesRegex(Pending, "cache"):
                self.verify()

    def test_drained_history_only(self):
        status = self.locations["web"][0]["status"]
        old = deepcopy(status["versions"][0])
        old["workload"] = 2
        status["versions"].insert(0, old)
        self.assertIsNone(ready_version(status, 4))
        counts = old["containers"]["web"]["resources"]
        counts.update(replicas=0, replicasReady=0)
        self.verify()
        del counts["replicas"]
        self.assertIsNone(ready_version(status, 4))

    def test_stale_configured_or_running_image(self):
        self.locations["web"] = [location("old")]
        with self.assertRaisesRegex(Pending, "stale image"):
            self.verify()
        self.locations["web"] = [location(IMAGE)]
        self.rows["web"]["spec"]["containers"][0]["image"] = "old"
        with self.assertRaisesRegex(Pending, "stale image"):
            self.verify()

    def test_verified_digest_image_ref_is_accepted(self):
        self.rows["web"]["spec"]["containers"][0]["image"] = DIGEST_IMAGE
        self.locations["web"] = [location(DIGEST_IMAGE)]
        self.verify()
        self.locations["web"] = [location(IMAGE)]
        self.verify()

    def test_unverified_or_wrong_digest_image_ref_is_rejected(self):
        wrong = f"{IMAGE}@sha256:{'b' * 64}"
        self.rows["web"]["spec"]["containers"][0]["image"] = wrong
        self.locations["web"] = [location(wrong)]
        with self.assertRaisesRegex(Pending, "stale image"):
            self.verify()
        self.rows["web"]["spec"]["containers"][0]["image"] = DIGEST_IMAGE
        self.locations["web"] = [location(wrong)]
        with self.assertRaisesRegex(Pending, "stale image"):
            self.verify()
        other_tag = f"/org/example/image/preview-42:7_old@{DIGEST}"
        self.rows["web"]["spec"]["containers"][0]["image"] = other_tag
        self.locations["web"] = [location(other_tag)]
        with self.assertRaisesRegex(Pending, "stale image"):
            self.verify()
        self.rows["web"]["spec"]["containers"][0]["image"] = DIGEST_IMAGE
        self.locations["web"] = [location(DIGEST_IMAGE)]
        for bad_details in ({}, {"digest": "sha256:short"}, LockError("unreachable")):
            with self.subTest(bad_details=bad_details):
                self.image_details = bad_details
                with self.assertRaisesRegex(Pending, "digest"):
                    self.verify()

    @patch("review_workloads.time.sleep")
    def test_partial_replica_timeout(self, sleep):
        status = self.locations["cache"][0]["status"]
        status["versions"][0]["containers"]["web"]["resources"]["replicasReady"] = 0
        with self.assertRaisesRegex(LockError, "timed out"):
            self.app.wait("west", {"web": "web"}, self.roles, IMAGE)
        self.assertEqual(sleep.call_count, 11)


if __name__ == "__main__":
    unittest.main()
