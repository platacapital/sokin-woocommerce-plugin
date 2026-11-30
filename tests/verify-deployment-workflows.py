# /// script
# requires-python = ">=3.10"
# dependencies = ["PyYAML>=6.0"]
# ///
"""Run with uv run tests/verify-deployment-workflows.py. No remote services used."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest

import yaml


ROOT = Path(__file__).resolve().parent.parent


def workflow(name):
    return yaml.safe_load((ROOT / ".github/workflows" / name).read_text())


def step(document, job, name):
    return next(item for item in document["jobs"][job]["steps"] if item["name"] == name)


def github_script(script, cwd, state="open"):
    harness = """
const fs = require('fs');
const input = JSON.parse(fs.readFileSync(0, 'utf8'));
const outputs = {};
const core = {setOutput: (key, value) => { outputs[key] = String(value); }};
const github = {rest: {pulls: {get: async (args) => {
  if (args.pull_number !== 58 || args.owner !== 'platacapital') throw Error('Wrong PR');
  return {data: {state: input.state}};
}}}};
const context = {repo: {owner: 'platacapital', repo: 'sokin-woocommerce-plugin'}, issue: {number: 58}};
(async () => {
  const run = new (Object.getPrototypeOf(async function(){}).constructor)('require', 'core', 'github', 'context', input.script);
  const result = await run(require, core, github, context);
  console.log(JSON.stringify({outputs, result}));
})();
"""
    result = subprocess.run(
        ["node", "-e", harness], cwd=cwd, input=json.dumps({"script": script, "state": state}),
        text=True, capture_output=True, check=True,
    )
    return json.loads(result.stdout)


class DeploymentWorkflows(unittest.TestCase):
    def setUp(self):
        self.fixture = tempfile.TemporaryDirectory(prefix="sokin-workflows-")
        self.addCleanup(self.fixture.cleanup)
        self.root = Path(self.fixture.name)
        self.host = self.root / "deployments-wordpress"
        self.host.mkdir()
        self.commands = self.root / "commands"
        binaries = self.root / "bin"
        binaries.mkdir()
        compose = binaries / "docker-compose"
        compose.write_text(
            "#!/bin/sh\n"
            'printf "compose %s\\n" "$*" >> "$TEST_COMMANDS"\n'
            'if [ -n "${TEST_COMPOSE_GATE:-}" ] && [ "$1" = up ]; then\n'
            '  touch "$TEST_COMPOSE_GATE.started"\n'
            '  while [ ! -f "$TEST_COMPOSE_GATE" ]; do sleep 0.05; done\n'
            "fi\n"
        )
        compose.chmod(0o755)
        self.env = {**os.environ, "PATH": f"{binaries}:{os.environ['PATH']}", "TEST_COMMANDS": str(self.commands)}
        self.release = workflow("deploy-release.yaml")

    def read_release(self, has_cron, disables_wp_cron=None):
        if disables_wp_cron is None:
            disables_wp_cron = has_cron
        tag = self.root / ("current-tag" if has_cron else "legacy-tag")
        tag.mkdir(exist_ok=True)
        compose = "services:\n  wordpress:\n    image: fixture\n"
        if disables_wp_cron:
            compose += "    environment:\n      SOKIN_DISABLE_WP_CRON: \"1\"\n"
        (tag / "docker-compose.deploy.yml").write_text(compose)
        if has_cron:
            (tag / "scripts").mkdir(exist_ok=True)
            (tag / "scripts/manage-wp-cron.sh").write_text(
                '#!/bin/sh\nprintf "cron %s\\n" "$1" >> "$TEST_COMMANDS"\n'
            )
        result = github_script(step(self.release, "deploy", "Read deployment files")["with"]["script"], tag)
        self.assertEqual(result["result"], compose)
        self.assertEqual(result["outputs"]["has_host_cron"], "true" if has_cron else "false")
        return result

    def run_host_script(self, script, values, extra_env=None):
        import re

        rendered = re.sub(r"\$\{\{\s*(.*?)\s*\}\}", lambda match: values.get(match[1], "fixture"), script)
        rendered = rendered.replace("~/deployments-wordpress", str(self.host))
        env = self.env if extra_env is None else {**self.env, **extra_env}
        subprocess.run(["bash", "-c", rendered], cwd=self.root, env=env, check=True)

    def deploy_release(self, result, extra_env=None):
        values = {f"steps.compose_file.outputs.{key}": value for key, value in result["outputs"].items()}
        values["steps.compose_file.outputs.result"] = result["result"]
        self.run_host_script(step(self.release, "deploy", "Deploy via SSH")["with"]["script"], values, extra_env)

    def test_old_tag_without_helper_still_deploys(self):
        self.deploy_release(self.read_release(False))
        self.assertEqual(self.commands.read_text().splitlines(), ["compose down", "compose pull", "compose up -d --force-recreate"])

    def test_rollback_removes_existing_schedule(self):
        self.deploy_release(self.read_release(True))
        self.deploy_release(self.read_release(False))
        self.assertEqual(self.commands.read_text().splitlines(), [
            "cron install", "compose down", "compose pull", "compose up -d --force-recreate", "cron install",
            "compose down", "compose pull", "compose up -d --force-recreate", "cron remove",
        ])

    def test_schedule_follows_compose_file_not_helper_presence(self):
        self.deploy_release(self.read_release(True, disables_wp_cron=False))
        self.assertEqual(self.commands.read_text().splitlines(), [
            "compose down", "compose pull", "compose up -d --force-recreate", "cron remove",
        ])
        compose = (self.host / "demo" / "docker-compose.yml").read_text()
        self.assertNotIn("SOKIN_DISABLE_WP_CRON", compose)

    def test_disabled_wp_cron_without_helper_does_not_replace_containers(self):
        with self.assertRaises(subprocess.CalledProcessError):
            self.deploy_release(self.read_release(False, disables_wp_cron=True))
        self.assertFalse(self.commands.exists())

    def test_demo_deploys_are_serialized_and_finish_consistent(self):
        deploy = self.release["jobs"]["deploy"]["concurrency"]
        self.assertEqual(deploy["group"], "wordpress-demo")
        self.assertFalse(deploy["cancel-in-progress"])
        script = step(self.release, "deploy", "Deploy via SSH")["with"]["script"]
        self.assertIn(".demo-deploy.lock", script)
        self.assertIn("flock 9", script)

        gate = self.root / "compose-gate"
        legacy = self.read_release(False)
        current = self.read_release(True)
        errors = []

        def run(result, extra):
            try:
                self.deploy_release(result, extra)
            except subprocess.CalledProcessError as exc:
                errors.append(exc)

        first = threading.Thread(target=run, args=(legacy, {"TEST_COMPOSE_GATE": str(gate)}))
        second = threading.Thread(target=run, args=(current, None))
        first.start()
        try:
            deadline = time.monotonic() + 10
            while not Path(f"{gate}.started").exists():
                if time.monotonic() > deadline:
                    self.fail("legacy deploy did not reach container startup")
                time.sleep(0.05)
            second.start()
            time.sleep(0.4)
            self.assertNotIn("cron", self.commands.read_text())
            gate.write_text("go\n")
            first.join(10)
            second.join(10)
        finally:
            gate.write_text("go\n")
            first.join(10)
            second.join(10)
        self.assertFalse(first.is_alive() or second.is_alive())
        self.assertEqual(errors, [])
        self.assertEqual(self.commands.read_text().splitlines(), [
            "compose down", "compose pull", "compose up -d --force-recreate",
            "cron install", "compose down", "compose pull", "compose up -d --force-recreate", "cron install",
        ])
        self.assertIn('SOKIN_DISABLE_WP_CRON: "1"', (self.host / "demo" / "docker-compose.yml").read_text())

    def test_deploy_and_teardown_share_non_cancelling_queue(self):
        deploy = workflow("deploy-pr.yaml")["jobs"]["deploy"]["concurrency"]
        teardown = workflow("teardown-pr.yaml")["jobs"]["teardown"]["concurrency"]
        self.assertEqual(deploy["group"], teardown["group"])
        self.assertFalse(deploy["cancel-in-progress"] or teardown["cancel-in-progress"])
        # GitHub's default single pending slot could cancel a queued teardown.
        self.assertEqual((deploy["queue"], teardown["queue"]), ("max", "max"))

    def test_closed_pr_skips_all_deployment_side_effects(self):
        deploy = workflow("deploy-pr.yaml")
        gate = step(deploy, "deploy", "Check PR state")["with"]["script"]
        for state in ("open", "closed"):
            outputs = github_script(gate, self.root, state)["outputs"]
            for name in ("Read deployment files", "Deploy via SSH", "Post PR Comment with Deployment URL"):
                condition = step(deploy, "deploy", name)["if"]
                result = subprocess.run([
                    "node", "-e",
                    'const steps = JSON.parse(process.argv[1]); console.log(Function("steps", "return (" + process.argv[2] + ")")(steps));',
                    json.dumps({"pr_state": {"outputs": outputs}}), condition,
                ], text=True, capture_output=True, check=True)
                self.assertEqual(result.stdout.strip(), "true" if state == "open" else "false")

    def test_pr_deploy_and_teardown_share_host_lock(self):
        deploy_script = step(workflow("deploy-pr.yaml"), "deploy", "Deploy via SSH")["with"]["script"]
        teardown_script = step(workflow("teardown-pr.yaml"), "teardown", "Teardown via SSH")["with"]["script"]
        lock = '.pr-${{ github.event.number }}.deploy.lock'
        self.assertIn(lock, deploy_script)
        self.assertIn(lock, teardown_script)
        self.assertIn("flock 9", deploy_script)
        self.assertIn("flock 9", teardown_script)

        gate = self.root / "pr-compose-gate"
        values = {
            "github.event.number": "58",
            "github.sha": "abc",
            "steps.compose_file.outputs.result": "services: {}\n",
            "steps.compose_file.outputs.host_cron": '#!/bin/sh\nprintf "cron %s\\n" "$1" >> "$TEST_COMMANDS"\n',
        }
        errors = []

        def run(script, extra):
            try:
                self.run_host_script(script, values, extra)
            except subprocess.CalledProcessError as exc:
                errors.append(exc)

        deploy = threading.Thread(target=run, args=(deploy_script, {"TEST_COMPOSE_GATE": str(gate)}))
        teardown = threading.Thread(target=run, args=(teardown_script, None))
        deploy.start()
        try:
            deadline = time.monotonic() + 10
            while not Path(f"{gate}.started").exists():
                if time.monotonic() > deadline:
                    self.fail("PR deploy did not reach container startup")
                time.sleep(0.05)
            teardown.start()
            time.sleep(0.4)
            self.assertTrue((self.host / "pr-58").is_dir())
            self.assertNotIn("cron remove", self.commands.read_text())
            gate.write_text("go\n")
            deploy.join(10)
            teardown.join(10)
        finally:
            gate.write_text("go\n")
            deploy.join(10)
            teardown.join(10)
        self.assertFalse(deploy.is_alive() or teardown.is_alive())
        self.assertEqual(errors, [])
        self.assertEqual(self.commands.read_text().splitlines(), [
            "cron install", "compose down", "compose pull", "compose up -d --force-recreate",
            "cron remove", "compose -p pr-58 down",
        ])
        self.assertFalse((self.host / "pr-58").exists())

    def test_teardown_handles_no_deployment_and_removes_existing_one(self):
        script = step(workflow("teardown-pr.yaml"), "teardown", "Teardown via SSH")["with"]["script"]
        self.run_host_script(script, {"github.event.number": "58"})
        self.assertFalse(self.commands.exists())
        deployment = self.host / "pr-58"
        deployment.mkdir()
        (deployment / "manage-wp-cron.sh").write_text('#!/bin/sh\nprintf "cron %s\\n" "$1" >> "$TEST_COMMANDS"\n')
        self.run_host_script(script, {"github.event.number": "58"})
        self.assertEqual(self.commands.read_text().splitlines(), ["cron remove", "compose -p pr-58 down"])
        self.assertFalse(deployment.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
