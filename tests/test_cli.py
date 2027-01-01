#!/usr/bin/env python3
"""Contract and end-to-end integration tests for standalone `tools/cli/` (#99)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
CLI_DIR = REPO_ROOT / "tools" / "cli"
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import check_repo_hygiene  # noqa: E402


def _load_yaml_or_skip(test_case: unittest.TestCase, text: str) -> dict:
    try:
        import yaml
    except ModuleNotFoundError:
        if os.environ.get("CI", "").lower() == "true":
            raise
        test_case.skipTest("PyYAML not installed")
    return yaml.safe_load(text)


def _clean_moon_env() -> dict[str, str]:
    env = os.environ.copy()
    for var in ("MOON_WORK", "MOON_NO_WORKSPACE", "MOON_BUILD_DIR", "MOON_MOD"):
        env.pop(var, None)
    return env


def _build_native_cli() -> Path:
    moon = shutil.which("moon")
    if not moon:
        raise unittest.SkipTest("requires MoonBit toolchain on PATH")
    res = subprocess.run(
        [moon, "-C", str(CLI_DIR), "build", "--target", "native", "--release"],
        cwd=REPO_ROOT,
        env=_clean_moon_env(),
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=False,
    )
    if res.returncode != 0:
        raise AssertionError(
            f"Failed to build tools/cli native binary (exit {res.returncode}):\n"
            f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    candidates = list(
        (CLI_DIR / "_build" / "native" / "release" / "build").rglob("latticelog_cli.exe")
    )
    if not candidates:
        candidates = list(
            (CLI_DIR / "_build" / "native" / "release" / "build").rglob("latticelog_cli")
        )
    if not candidates:
        raise AssertionError("Native latticelog_cli binary not found after moon build")
    return candidates[0]


class StandaloneCliContractTests(unittest.TestCase):
    def test_workspace_isolation_zero_external_deps_and_hygiene(self) -> None:
        root_work = (REPO_ROOT / "moon.work").read_text(encoding="utf-8")
        self.assertNotIn("tools/cli", root_work)

        self.assertTrue((CLI_DIR / "moon.work").is_file(), "missing tools/cli/moon.work")
        self.assertTrue((CLI_DIR / "moon.mod").is_file(), "missing tools/cli/moon.mod")
        self.assertTrue((CLI_DIR / "moon.pkg").is_file(), "missing tools/cli/moon.pkg")

        cli_work = (CLI_DIR / "moon.work").read_text(encoding="utf-8")
        self.assertIn("../../datalog", cli_work)
        self.assertIn("../../tools/codegen", cli_work)
        self.assertIn('"."', cli_work)

        cli_mod = (CLI_DIR / "moon.mod").read_text(encoding="utf-8")
        self.assertIn('name = "wehhew/latticelog_cli"', cli_mod)
        self.assertIn('license = "Apache-2.0"', cli_mod)
        self.assertIn("+missing_doc", cli_mod)
        # Zero third-party dependencies (only wehhew/latticelog and wehhew/latticelog_codegen)
        deps = re.findall(r'"([^"]+@[^"]+)"', cli_mod)
        for dep in deps:
            self.assertTrue(
                dep.startswith(("wehhew/latticelog@", "wehhew/latticelog_codegen@")),
                f"Unexpected external dependency in tools/cli/moon.mod: {dep}",
            )

        # Shared canonical codecs stay byte-identical to bindings/js/bridge/
        for shared in ("value_codec.mbt", "shred_codec.mbt"):
            self.assertEqual(
                (CLI_DIR / shared).read_bytes(),
                (REPO_ROOT / "bindings" / "js" / "bridge" / shared).read_bytes(),
                f"tools/cli/{shared} drifted from bindings/js/bridge/{shared}",
            )

        self.assertIn("tools/cli/dist/*", check_repo_hygiene._FORBIDDEN_GLOBS)
        gitignore = (REPO_ROOT / ".gitignore").read_text(encoding="utf-8").splitlines()
        self.assertIn("tools/cli/dist/", gitignore)

    def test_release_workflow_and_npm_launcher_strictly_4_platforms(self) -> None:
        wf_path = REPO_ROOT / ".github" / "workflows" / "release.yml"
        wf_text = wf_path.read_text(encoding="utf-8")
        # Hard red-team ban on darwin-x64 / macos-15-intel
        self.assertNotIn("darwin-x64", wf_text)
        self.assertNotIn("macos-15-intel", wf_text)

        wf = _load_yaml_or_skip(self, wf_text)
        jobs = wf["jobs"]
        self.assertIn("build-cli-native", jobs)
        cli_job = jobs["build-cli-native"]
        self.assertIs(cli_job.get("strategy", {}).get("fail-fast"), False)
        entries = cli_job["strategy"]["matrix"]["include"]
        platforms = [e["platform"] for e in entries]
        self.assertEqual(
            platforms,
            ["linux-x64", "linux-arm64", "darwin-arm64", "win32-x64"],
        )
        # Verify Windows pwsh fail-closed error handling + unzip workaround + macOS codesign
        self.assertIn("$PSNativeCommandUseErrorActionPreference = $true", wf_text)
        self.assertIn("Ensure unzip is available on PATH", wf_text)
        self.assertIn("codesign --force --sign -", wf_text)
        self.assertIn("export LC_ALL=C && sha256sum", wf_text)

        # Optional @latticelog/cli npm launcher package metadata must also match 4 platforms only
        npm_pkg_path = CLI_DIR / "npm" / "cli" / "package.json"
        self.assertTrue(npm_pkg_path.is_file(), "missing tools/cli/npm/cli/package.json")
        npm_pkg = json.loads(npm_pkg_path.read_text(encoding="utf-8"))
        self.assertEqual(npm_pkg["name"], "@latticelog/cli")
        opt_deps = sorted(npm_pkg.get("optionalDependencies", {}).keys())
        self.assertEqual(
            opt_deps,
            [
                "@latticelog/cli-darwin-arm64",
                "@latticelog/cli-linux-arm64",
                "@latticelog/cli-linux-x64",
                "@latticelog/cli-win32-x64",
            ],
        )
        launcher_text = (CLI_DIR / "npm" / "cli" / "bin" / "latticelog.mjs").read_text(
            encoding="utf-8"
        )
        self.assertNotIn("darwin-x64", launcher_text)

        if shutil.which("node"):
            chk = subprocess.run(
                ["node", "scripts/package_npm_cli.mjs", "--check"],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(chk.returncode, 0, chk.stderr)

            # Dry-run stage all 4 platform packages + meta package into temp dir
            with tempfile.TemporaryDirectory(prefix="latticelog_cli_stage_") as tmp_str:
                tmp = Path(tmp_str)
                bins = tmp / "bins"
                for plat, fname in (
                    ("linux-x64", "latticelog"),
                    ("linux-arm64", "latticelog"),
                    ("darwin-arm64", "latticelog"),
                    ("win32-x64", "latticelog.exe"),
                ):
                    p = bins / plat / fname
                    p.parent.mkdir(parents=True, exist_ok=True)
                    p.write_bytes(b"stub")
                out = tmp / "staged"
                st = subprocess.run(
                    [
                        "node",
                        "scripts/package_npm_cli.mjs",
                        "--binaries-dir",
                        str(bins),
                        "--out-dir",
                        str(out),
                    ],
                    cwd=REPO_ROOT,
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    check=False,
                )
                self.assertEqual(st.returncode, 0, st.stderr)
                for expected_dir in (
                    "cli",
                    "cli-linux-x64",
                    "cli-linux-arm64",
                    "cli-darwin-arm64",
                    "cli-win32-x64",
                ):
                    self.assertTrue((out / expected_dir / "package.json").is_file())


@unittest.skipUnless(shutil.which("moon"), "requires MoonBit toolchain on PATH")
class StandaloneCliE2ETests(unittest.TestCase):
    bin_path: Path

    @classmethod
    def setUpClass(cls) -> None:
        cls.bin_path = _build_native_cli()

    def _run_cli(
        self, args: list[str], *, stdin_text: str | None = None
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(self.bin_path), *args],
            cwd=REPO_ROOT,
            input=stdin_text,
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )

    def test_version_check_eval_explain_test_gen_and_serve_jsonl(self) -> None:
        # 1. --version
        ver = self._run_cli(["--version"])
        self.assertEqual(ver.returncode, 0, ver.stderr)
        self.assertIn("latticelog", ver.stdout)

        with tempfile.TemporaryDirectory(prefix="latticelog_cli_e2e_") as tmp_str:
            tmp = Path(tmp_str)
            prog = tmp / "graph.dl"
            prog.write_text(
                "\n".join(
                    [
                        "rel Edge(src: Str, dst: Str).",
                        "rel Reach(src: Str, dst: Str).",
                        '@rule("base") Reach(x, y) :- Edge(x, y).',
                        '@rule("step") Reach(x, z) :- Reach(x, y), Edge(y, z).',
                        "lat Dist(u: Str, v: Str; d: Min<Int>).",
                        "Dist(x, y; 1) :- Edge(x, y).",
                        "Dist(x, z; d1 + 1) :- Dist(x, y; d1), Edge(y, z).",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            bad_prog = tmp / "bad.dl"
            bad_prog.write_text(
                "rel A(x: Int).\nlat B(x: Int; v: Max<Int>).\nB(x; v) :- B(x; v), v == 1.\n",
                encoding="utf-8",
            )

            # 2. check (valid + invalid text & json)
            chk_ok = self._run_cli(["check", str(prog), "--format", "json"])
            self.assertEqual(chk_ok.returncode, 0, chk_ok.stderr)
            chk_ok_obj = json.loads(chk_ok.stdout)
            self.assertTrue(chk_ok_obj["ok"])
            self.assertEqual(chk_ok_obj["diagnostics"], [])
            self.assertEqual(len(chk_ok_obj["decl_spans"]), 3)

            chk_bad = self._run_cli(["check", str(bad_prog), "--format", "json"])
            self.assertNotEqual(chk_bad.returncode, 0)
            chk_bad_obj = json.loads(chk_bad.stdout)
            self.assertFalse(chk_bad_obj["ok"])
            self.assertTrue(any(d["code"] == "E006" for d in chk_bad_obj["diagnostics"]))

            # 3. eval (json, table, sarif)
            facts_json = tmp / "facts.json"
            facts_json.write_text(
                json.dumps({"Edge": [["a", "b"], ["b", "c"]]}),
                encoding="utf-8",
            )
            ev_json = self._run_cli(
                ["eval", str(prog), "--facts", str(facts_json), "--query", "Reach", "--format", "json"]
            )
            self.assertEqual(ev_json.returncode, 0, ev_json.stderr)
            ev_obj = json.loads(ev_json.stdout)
            self.assertTrue(ev_obj["ok"])
            self.assertEqual(len(ev_obj["results"]["Reach"]), 3)

            ev_tbl = self._run_cli(
                ["eval", str(prog), "--facts", str(facts_json), "--query", "Dist", "--format", "table"]
            )
            self.assertEqual(ev_tbl.returncode, 0, ev_tbl.stderr)
            self.assertIn("Dist", ev_tbl.stdout)
            self.assertIn("a", ev_tbl.stdout)

            ev_sarif = self._run_cli(
                ["eval", str(prog), "--facts", str(facts_json), "--query", "Reach", "--format", "sarif"]
            )
            self.assertEqual(ev_sarif.returncode, 0, ev_sarif.stderr)
            sarif_doc = json.loads(ev_sarif.stdout)
            self.assertEqual(sarif_doc["version"], "2.1.0")
            self.assertEqual(len(sarif_doc["runs"][0]["results"]), 3)
            schema_path = os.environ.get("LATTICELOG_SARIF_SCHEMA_PATH", "").strip()
            require_schema = os.environ.get("LATTICELOG_REQUIRE_SARIF_SCHEMA", "") == "1"
            if schema_path and Path(schema_path).is_file():
                try:
                    import jsonschema  # type: ignore[import-not-found]
                except ModuleNotFoundError:
                    tools_dir = os.environ.get("LATTICELOG_NPM_TOOLS_DIR", "")
                    if tools_dir and (Path(tools_dir) / "node_modules" / "ajv").is_dir():
                        sarif_p = tmp / "cli_eval.sarif.json"
                        sarif_p.write_text(json.dumps(sarif_doc), encoding="utf-8")
                        js_check = (
                            "const fs = require('fs');"
                            "const Ajv = require('ajv');"
                            "const addFormats = require('ajv-formats');"
                            "const ajv = new Ajv({ strict: false, allErrors: true, validateSchema: false });"
                            "addFormats(ajv);"
                            "const schema = JSON.parse(fs.readFileSync(process.argv[1], 'utf8'));"
                            "delete schema.$schema; delete schema.id;"
                            "const doc = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));"
                            "const validate = ajv.compile(schema);"
                            "if (!validate(doc)) { console.error(JSON.stringify(validate.errors, null, 2)); process.exit(1); }"
                        )
                        env = os.environ.copy()
                        env["NODE_PATH"] = str(Path(tools_dir) / "node_modules")
                        chk_proc = subprocess.run(
                            ["node", "-e", js_check, schema_path, str(sarif_p)],
                            capture_output=True,
                            text=True,
                            env=env,
                            check=False,
                        )
                        self.assertEqual(chk_proc.returncode, 0, msg=chk_proc.stderr)
                    elif require_schema:
                        self.fail("LATTICELOG_REQUIRE_SARIF_SCHEMA=1 requires python jsonschema or node ajv")
                else:
                    schema = json.loads(Path(schema_path).read_text(encoding="utf-8"))
                    validator = jsonschema.Draft4Validator(
                        schema, format_checker=jsonschema.FormatChecker()
                    )
                    errors = list(validator.iter_errors(sarif_doc))
                    self.assertEqual(errors, [], f"CLI SARIF failed OASIS schema validation: {errors}")

            # 4. explain (json, mermaid, tree)
            for fmt in ("json", "mermaid", "tree"):
                exp = self._run_cli(
                    [
                        "explain",
                        str(prog),
                        "--facts",
                        str(facts_json),
                        "--rel",
                        "Reach",
                        "--key",
                        '["a","c"]',
                        "--format",
                        fmt,
                    ]
                )
                self.assertEqual(exp.returncode, 0, f"explain --format {fmt} failed: {exp.stderr}")
                if fmt == "json":
                    exp_obj = json.loads(exp.stdout)
                    self.assertTrue(exp_obj["found"])
                    self.assertGreaterEqual(len(exp_obj["proof"]["nodes"]), 3)
                elif fmt == "mermaid":
                    self.assertIn("flowchart TD", exp.stdout)
                else:
                    self.assertIn("Reach", exp.stdout)

            # 5. test (declarative golden suite: rows + absent + explain + expect_error)
            suite_path = tmp / "graph.test.json"
            suite_path.write_text(
                json.dumps(
                    {
                        "name": "graph-golden",
                        "cases": [
                            {
                                "name": "reach-and-dist",
                                "program_file": "graph.dl",
                                "provenance": True,
                                "facts": {"Edge": [["a", "b"], ["b", "c"]]},
                                "expect_rows": {
                                    "Reach": [
                                        {"src": "a", "dst": "b"},
                                        {"src": "a", "dst": "c"},
                                        {"src": "b", "dst": "c"},
                                    ]
                                },
                                "expect_absent": [{"rel": "Reach", "key": ["c", "a"]}],
                                "expect_explain": [
                                    {
                                        "rel": "Reach",
                                        "key": ["a", "c"],
                                        "min_nodes": 3,
                                        "contains_rule": "step",
                                    }
                                ],
                            },
                            {
                                "name": "e006-rejected",
                                "program_file": "bad.dl",
                                "expect_error": "E006",
                            },
                        ],
                    }
                ),
                encoding="utf-8",
            )
            t_res = self._run_cli(["test", str(tmp), "--format", "json"])
            self.assertEqual(t_res.returncode, 0, t_res.stderr)
            t_obj = json.loads(t_res.stdout)
            self.assertTrue(t_obj["ok"])
            self.assertEqual(t_obj["passed"], 2)
            self.assertEqual(t_obj["failed"], 0)

            # 6. gen (--lang moonbit & --lang ts + --check drift detection)
            mbt_out = tmp / "graph_gen.mbt"
            g_mbt = self._run_cli(["gen", str(prog), "--lang", "moonbit", "--out", str(mbt_out)])
            self.assertEqual(g_mbt.returncode, 0, g_mbt.stderr)
            self.assertIn("#derive(Eq, @debug.Debug)", mbt_out.read_text(encoding="utf-8"))
            self.assertIn("pub fn retract_key_dist(", mbt_out.read_text(encoding="utf-8"))
            self.assertIn("pub fn explain_reach(", mbt_out.read_text(encoding="utf-8"))

            g_chk_ok = self._run_cli(
                ["gen", str(prog), "--lang", "moonbit", "--out", str(mbt_out), "--check"]
            )
            self.assertEqual(g_chk_ok.returncode, 0, g_chk_ok.stderr)
            mbt_out.write_text(mbt_out.read_text(encoding="utf-8") + "\n// drift\n", encoding="utf-8")
            g_chk_drift = self._run_cli(
                ["gen", str(prog), "--lang", "moonbit", "--out", str(mbt_out), "--check"]
            )
            self.assertNotEqual(g_chk_drift.returncode, 0)

            ts_out = tmp / "graph_gen.ts"
            g_ts = self._run_cli(["gen", str(prog), "--lang", "ts", "--out", str(ts_out)])
            self.assertEqual(g_ts.returncode, 0, g_ts.stderr)
            self.assertIn("export interface ReachRow", ts_out.read_text(encoding="utf-8"))
            self.assertIn("export function explainDist(", ts_out.read_text(encoding="utf-8"))

            # 7. serve-jsonl (lifecycle, fork isolation, structured DatalogError, EOF shutdown)
            rpcs = [
                {"id": 1, "method": "version"},
                {"id": 2, "method": "create", "params": {"config": {"enable_provenance": True}}},
                {"id": 3, "method": "load_program", "params": {"handle": 1, "program": prog.read_text(encoding="utf-8")}},
                {"id": 4, "method": "add_facts", "params": {"handle": 1, "rel": "Edge", "rows": [["a", "b"]]}},
                {"id": 5, "method": "fork", "params": {"handle": 1}},
                {"id": 6, "method": "add_fact", "params": {"handle": 2, "rel": "Edge", "row": ["b", "c"]}},
                {"id": 7, "method": "run", "params": {"handle": 1}},
                {"id": 8, "method": "run", "params": {"handle": 2}},
                {"id": 9, "method": "query", "params": {"handle": 1, "rel": "Reach"}},
                {"id": 10, "method": "query", "params": {"handle": 2, "rel": "Reach"}},
                {"id": 11, "method": "explain", "params": {"handle": 2, "rel": "Reach", "key": ["a", "c"]}},
                {"id": 12, "method": "query", "params": {"handle": 1, "rel": "NoSuchRel"}},
                {"id": 13, "method": "dispose", "params": {"handle": 2}},
                {"id": 14, "method": "dispose", "params": {"handle": 1}},
            ]
            srv = self._run_cli(
                ["serve-jsonl"],
                stdin_text="\n".join(json.dumps(r) for r in rpcs) + "\n",
            )
            self.assertEqual(srv.returncode, 0, srv.stderr)
            resps = [json.loads(line) for line in srv.stdout.splitlines() if line.strip()]
            self.assertEqual(len(resps), len(rpcs))
            by_id = {r["id"]: r for r in resps}
            self.assertTrue(by_id[1]["ok"])
            self.assertEqual(by_id[2]["result"]["handle"], 1)
            self.assertEqual(by_id[5]["result"]["handle"], 2)
            # Parent handle 1 only has a->b; forked child handle 2 has a->b, b->c, a->c
            self.assertEqual(len(by_id[9]["result"]["rows"]), 1)
            self.assertEqual(len(by_id[10]["result"]["rows"]), 3)
            self.assertIsNotNone(by_id[11]["result"]["proof"])
            # Structured DatalogError framing for unknown relation (E005)
            self.assertFalse(by_id[12]["ok"])
            self.assertEqual(by_id[12]["error"]["code"], "E005")
            self.assertTrue(by_id[13]["ok"])
            self.assertTrue(by_id[14]["ok"])

    def test_serve_jsonl_interactive_streaming_and_npm_launcher(self) -> None:
        # Interactive persistent stdio RPC session (verifies immediate flush per line + clean EOF exit)
        proc = subprocess.Popen(
            [str(self.bin_path), "serve-jsonl"],
            cwd=REPO_ROOT,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
        )
        assert proc.stdin is not None and proc.stdout is not None
        try:
            def rpc(payload: dict) -> dict:
                proc.stdin.write(json.dumps(payload) + "\n")
                proc.stdin.flush()
                line = proc.stdout.readline()
                self.assertTrue(line.strip(), "serve-jsonl closed stdout unexpectedly")
                return json.loads(line)

            r_create = rpc({"id": "c1", "method": "create", "params": {"config": {"enable_provenance": True}}})
            self.assertTrue(r_create["ok"])
            h = r_create["result"]["handle"]
            self.assertTrue(
                rpc({"id": "p1", "method": "load_program", "params": {"handle": h, "program": "rel P(x: Int). rel Q(x: Int). Q(x) :- P(x)."}})["ok"]
            )
            self.assertTrue(rpc({"id": "a1", "method": "add_fact", "params": {"handle": h, "rel": "P", "row": [42]}})["ok"])
            self.assertTrue(rpc({"id": "r1", "method": "run", "params": {"handle": h}})["ok"])
            r_qk = rpc({"id": "qk1", "method": "query_key", "params": {"handle": h, "rel": "Q", "key": [42], "int_encoding": "number"}})
            self.assertTrue(r_qk["ok"])
            self.assertEqual(r_qk["result"]["row"], {"x": 42})
            r_bad = rpc({"id": "bad", "method": "unknown_rpc"})
            self.assertFalse(r_bad["ok"])
            self.assertEqual(r_bad["error"]["code"], "E_METHOD_NOT_FOUND")
            # Close stdin to verify clean EOF exit 0
            proc.stdin.close()
            rc = proc.wait(timeout=10)
            self.assertEqual(rc, 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            if proc.stdout is not None:
                proc.stdout.close()
            if proc.stderr is not None:
                proc.stderr.close()

        # Verify thin @latticelog/cli Node launcher forwards args & trims padded LATTICELOG_CLI_BIN
        if shutil.which("node"):
            env = os.environ.copy()
            env["LATTICELOG_CLI_BIN"] = f"  {self.bin_path}  "
            res = subprocess.run(
                ["node", str(CLI_DIR / "npm" / "cli" / "bin" / "latticelog.mjs"), "--version"],
                cwd=REPO_ROOT,
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("latticelog", res.stdout)

        # Verify empty explain --format mermaid outputs valid Mermaid and malformed test spec fails
        with tempfile.TemporaryDirectory(prefix="latticelog_cli_reg_") as tmp_str:
            tmp = Path(tmp_str)
            prog = tmp / "p.dl"
            prog.write_text("rel P(x: Str).\nP(\"a\").\n", encoding="utf-8")
            m_empty = self._run_cli(
                ["explain", str(prog), "--rel", "P", "--key", '["missing"]', "--format", "mermaid"]
            )
            self.assertEqual(m_empty.returncode, 0, m_empty.stderr)
            self.assertTrue(m_empty.stdout.startswith("flowchart TD\n"))
            self.assertIn("%% No derivation found", m_empty.stdout)

            # Duplicate --query flags deduplicate cleanly in table output
            dup_q = self._run_cli(
                ["eval", str(prog), "--query", "P", "--query", "P", "--format", "table"]
            )
            self.assertEqual(dup_q.returncode, 0, dup_q.stderr)
            self.assertEqual(dup_q.stdout.count("== P (1 row(s)) =="), 1)

            # Malformed expect_rows fails instead of silently passing
            bad_suite = tmp / "bad.test.json"
            bad_suite.write_text(
                json.dumps(
                    {
                        "name": "bad-schema",
                        "cases": [
                            {
                                "name": "wrong-type",
                                "program_file": "p.dl",
                                "expect_rows": ["not-an-object"],
                            }
                        ],
                    }
                ),
                encoding="utf-8",
            )
            bad_res = self._run_cli(["test", str(bad_suite), "--format", "json"])
            self.assertEqual(bad_res.returncode, 1)
            bad_obj = json.loads(bad_res.stdout)
            self.assertFalse(bad_obj["ok"])
            self.assertEqual(bad_obj["failed"], 1)


if __name__ == "__main__":
    unittest.main()
