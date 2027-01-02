#!/usr/bin/env python3
"""Opt-in review workload checks for runners sharing a deployment lock."""

import argparse
import json
import os
import re
import subprocess
import sys
import time

from deployment_lock import DeploymentLock, LockError, NotFound, Transient


MARKER = "cpflow/age-stop"
NOTHING_WRITTEN = 3  # Exit status of a stop that failed before its first write.


class Pending(Exception):
    """The rollout may still converge."""


def name(value):
    if not isinstance(value, str) or not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?", value):
        raise LockError("Invalid workload, container or location name.")
    return value


def stamp(row, offset=0):
    uid, version = row.get("id"), row.get("version")
    if not isinstance(uid, str) or not uid or type(version) is not int or version < 1:
        raise LockError("Unknown workload identity or version.")
    return f"{uid}:{version + offset}"


def suspended(row):
    spec = row["spec"]
    overrides = spec.get("localOptions", [])
    if not isinstance(overrides, list) or any(
            not isinstance(item, dict) or "suspend" in item for item in overrides):
        raise LockError("Unknown or overridden regional suspension. Inspect the workload before retrying.")
    value = spec["defaultOptions"].get("suspend")
    if type(value) is not bool:
        raise LockError("Unknown suspension state. Inspect the workload before retrying.")
    return value


def replicas_match(version, count):
    containers = version["containers"]
    if not isinstance(containers, dict) or not containers:
        return False
    for container in containers.values():
        resources = container["resources"]
        for key in ("replicas", "replicasReady"):
            if type(resources.get(key)) is not int or resources[key] != count:
                return False
    return True


def ready_version(status, revision):
    target, scale = status.get("expectedDeploymentVersion"), status.get("desiredScale")
    if (status.get("ready") is not True or status.get("deploying") is not False
            or type(target) is not int or type(scale) is not int or scale < 1
            or type(status.get("lastProcessedVersion")) is not int or status["lastProcessedVersion"] != revision):
        return None
    active = None
    for version in status["versions"]:
        if type(version.get("workload")) is not int:
            return None
        if version["workload"] != target:
            if not replicas_match(version, 0):
                return None
        elif (active is not None or version.get("ready") is not True
              or type(version.get("desiredScale")) is not int or version["desiredScale"] != scale or not replicas_match(version, scale)):
            return None
        else:
            active = version
    return active


class ReviewWorkloads:
    def __init__(self, lock):
        self.lock = lock
        self.write_started = False
        self.path = f"/org/{lock.org}/gvc/{lock.app}/workload"

    def retry_read(self, operation):
        for delay in (2, 5):
            try:
                return operation()
            except Transient:
                time.sleep(delay)
        return operation()

    def get(self, path):
        return self.retry_read(lambda: self.lock.request("GET", path))

    def verify_lock(self):
        return self.retry_read(self.lock.verify)

    def read(self, role):
        try:
            row = self.get(f"{self.path}/{name(role)}")
        except NotFound:
            raise NotFound(f"{role}: workload not found.") from None
        if row.get("name") != role:
            raise LockError(f"{role}: unexpected workload identity.")
        stamp(row)
        return row

    def confirm_absent(self, role):
        # A 404 alone can come from a proxy, and the list is empty when the app itself is gone.
        try:
            app = self.get(self.path.removesuffix("/workload"))
            listing = self.get(self.path)
            complete = isinstance(listing["items"], list) and not any(
                link["rel"] == "next" for link in listing.get("links", []))
            if app["name"] == self.lock.app and complete and role not in [item["name"] for item in listing["items"]]:
                return
        except (NotFound, KeyError, TypeError):
            pass
        raise LockError(f"{role}: could not confirm whether it exists.")

    def transition(self, role, row, stop):
        # Write the attribution and suspension together. A later edit, including
        # a resume followed by a manual stop, invalidates this generation.
        marker = stamp(row, 1) if stop else "resumed"
        self.verify_lock()
        current = self.read(role)
        if (stamp(current) != stamp(row) or suspended(current) != suspended(row)
                or current.get("tags", {}).get(MARKER) != row.get("tags", {}).get(MARKER)):
            raise LockError(f"{role}: workload changed during inspection.")
        self.write_started = True
        result = self.lock.request("PATCH", f"{self.path}/{role}", {
            "tags": {MARKER: marker}, "spec": {"defaultOptions": {"suspend": stop}},
        })
        if (stamp(result) != stamp(row, 1) or suspended(result) is not stop
                or result["tags"].get(MARKER) != marker):
            raise LockError(f"{role}: unexpected update. Inspect the workload and lock.")

    def preflight(self, roles, operation):
        self.verify_lock()
        changes = {}
        for role in roles:
            try:
                row = self.read(role)
            except NotFound:
                if operation != "resume":
                    raise
                self.confirm_absent(role)
                print(f"{role}: absent, nothing to resume", flush=True)
                continue
            if operation == "stop":
                if not suspended(row):
                    changes[role] = row
            elif suspended(row):
                if operation != "resume" or row.get("tags", {}).get(MARKER) != stamp(row):
                    raise LockError(f"{role}: suspended without current cleanup evidence. Confirm operator intent.")
                changes[role] = row
        for role, row in changes.items():
            self.transition(role, row, operation == "stop")
            print(f"{role}: {operation} verified", flush=True)

    def cli(self, operation, role):
        # Only the CLI computes status.readyLatest. Do not log its output.
        command = ["cpln", "workload", operation, role, "--gvc", self.lock.app,
                   "--org", self.lock.org, "-o", "json"]
        try:
            result = subprocess.run(command, capture_output=True, stdin=subprocess.DEVNULL, timeout=20)
            if result.returncode == 0:
                return json.loads(result.stdout)
        except (subprocess.TimeoutExpired, ValueError):
            pass
        raise Pending(f"{role}: CLI workload status unavailable")

    def digest_image(self, image, cache):
        if "value" not in cache:
            try:
                details = self.lock.request("GET", image)
            except LockError:
                raise Pending("image digest unavailable") from None
            digest = details.get("digest") if isinstance(details, dict) else None
            if not isinstance(digest, str) or not re.fullmatch(r"sha256:[a-f0-9]{64}", digest):
                raise Pending("image digest unavailable")
            cache["value"] = f"{image}@{digest}"
        return cache["value"]

    def verify_role(self, role, location, images, image, digest_cache):
        row = self.cli("get", role)
        if row.get("name") != role:
            raise LockError(f"{role}: unexpected workload identity.")
        stamp(row)
        if suspended(row):
            raise LockError(f"{role}: suspended during deployment.")
        if row["status"].get("ready") is not True or row["status"].get("readyLatest") is not True:
            raise Pending(f"{role}: workload not ready")
        items = self.cli("get-deployments", role)["items"]
        matches = [item for item in items if item["name"] == location]
        version = ready_version(matches[0]["status"], row["version"]) if len(matches) == 1 else None
        if not version:
            raise Pending(f"{role}: incomplete or ambiguous regional rollout")
        if not {c["name"] for c in row["spec"]["containers"]} <= set(version["containers"]):
            raise Pending(f"{role}: configured container missing from the rollout")
        if role in images:
            container = images[role]
            configured = [c.get("image") for c in row["spec"]["containers"] if c["name"] == container]
            running = version["containers"].get(container, {})
            running_image = running.get("image")
            allowed = {image}
            if any(isinstance(ref, str) and ref.startswith(image + "@") for ref in (*configured, running_image)):
                allowed.add(self.digest_image(image, digest_cache))
            if (len(configured) != 1 or configured[0] not in allowed
                    or running_image not in allowed or running.get("ready") is not True):
                raise Pending(f"{role}: stale image or unhealthy container")

    def verify(self, location, images, roles, image):
        self.lock.verify()
        digest_cache = {}
        for role in roles:
            try:
                self.verify_role(role, location, images, image, digest_cache)
            except (KeyError, TypeError, AttributeError):
                raise Pending(f"{role}: incomplete workload status") from None
        self.lock.verify()

    def wait(self, location, images, roles, image):
        for attempt in range(12):
            try:
                self.verify(location, images, roles, image)
                print(f"Verified {image} in {location}", flush=True)
                return
            except (Pending, Transient) as error:
                print(error, file=sys.stderr, flush=True)
            if attempt < 11:
                time.sleep(10)
        raise LockError("Regional readiness timed out.")


def unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise LockError("Duplicate policy key.")
    return result


def validate_policy(options):
    try:
        policy = json.loads(options.policy, object_pairs_hook=unique_keys)
        if set(policy) - {"images", "dependencies", "location"}:
            raise LockError("Unknown workload policy key.")
        images, dependencies = policy["images"], policy.get("dependencies", [])
        if not isinstance(images, dict) or not images or not isinstance(dependencies, list):
            raise LockError("Expected an image workload map and optional dependency list.")
        roles = [name(role) for role in [*images, *dependencies]]
        if len(set(roles)) != len(roles):
            raise LockError("Duplicate workload in policy.")
        for container in images.values():
            name(container)
        if options.operation != "stop":
            name(policy["location"])
            if options.primary not in images:
                raise LockError("Primary workload missing from the image map.")
    except (KeyError, TypeError, ValueError, AttributeError):
        raise LockError("Workload policy must be a JSON object with images and location.") from None
    return images, roles, policy.get("location")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("operation", choices=("validate", "stop", "resume", "check", "verify"))
    for key in ("org", "app", "owner", "receipt", "policy"):
        parser.add_argument("--" + key, required=True)
    parser.add_argument("--primary")
    parser.add_argument("--image")
    options = parser.parse_args()
    if "CPLN_ENDPOINT" in os.environ:
        raise LockError("Review workload checks require the default Control Plane API.")
    if not re.fullmatch(r".+-[1-9][0-9]*", options.app):
        raise LockError("Expected a numbered review app.")
    images, roles, location = validate_policy(options)
    if options.operation == "validate":
        return
    lock = DeploymentLock(options.org, options.app, options.owner, options.receipt)
    workloads = ReviewWorkloads(lock)
    if options.operation == "verify":
        if not re.fullmatch(re.escape(options.app) + r":[0-9]+_(?:[a-f0-9]{7}|[a-f0-9]{40})", options.image or ""):
            raise LockError("Expected the numbered image for this review app.")
        workloads.wait(location, images, roles, f"/org/{lock.org}/image/{options.image}")
        return
    try:
        workloads.preflight(roles, options.operation)
    except (LockError, KeyError, TypeError, ValueError, AttributeError, OSError) as error:
        if options.operation != "stop" or workloads.write_started:
            raise
        print(error if isinstance(error, LockError) else "Unknown workload or lock state.", file=sys.stderr)
        sys.exit(NOTHING_WRITTEN)


if __name__ == "__main__":
    try:
        main()
    except LockError as error:
        sys.exit(str(error))
    except (KeyError, TypeError, ValueError, AttributeError, OSError):
        sys.exit("Unknown workload or lock state. Inspect the review app before retrying.")
