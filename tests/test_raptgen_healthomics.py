"""Offline contract tests for raptgen/healthomics (RaptGen as a HealthOmics private workflow)."""
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).parents[1]
HO = ROOT / "raptgen" / "healthomics"
RUN = HO / "run.sh"
FAKE_IMAGE = "123456789012.dkr.ecr.us-west-2.amazonaws.com/example-repo:raptgen-cpu-test"
FAKE_PIPE = "123456789012.dkr.ecr.us-west-2.amazonaws.com/example-repo:git-test"


def run_params(**env):
    full = {"PATH": os.environ["PATH"], "AWS_REGION": "us-west-2", "RAPTGEN_IMAGE": FAKE_IMAGE}
    full.update(env)
    return subprocess.run(["bash", str(RUN), "params"], capture_output=True, text=True, env=full)


def load_job():
    sys.dont_write_bytecode = True  # keep raptgen/containers free of __pycache__
    spec = importlib.util.spec_from_file_location("raptgen_job", ROOT / "raptgen/containers/cpu/raptgen_job.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class WorkflowDefinitionTest(unittest.TestCase):
    def setUp(self):
        self.main = (HO / "main.nf").read_text()
        self.config = (HO / "nextflow.config").read_text()

    def test_processes_and_gpu_directive(self):
        for name in ("process TRIM", "process TRAIN", "process BENCH"):
            self.assertIn(name, self.main)
        # The accelerator closure must live in the config: a process-body closure cannot read inputs.
        self.assertNotIn("accelerator", self.main.split("process TRIM", 1)[1].replace("accelerator directive", ""))
        self.assertIn("withName: 'TRAIN|BENCH'", self.config)
        self.assertIn("accelerator = { device == 'cuda' ? [request: 1, type: params.gpu_type.toString()] : null }",
                      self.config)
        self.assertIn("gpu_type           = 'nvidia-tesla-a10g'", self.config)

    def test_healthomics_profile_exports_to_pubdir(self):
        self.assertIn("params.outdir     = '/mnt/workflow/pubdir'", self.config)
        self.assertIn("nextflowVersion = '>=24.10, <26'", self.config)
        self.assertNotIn("workflow.onComplete", self.main)

    def test_trimmed_reads_train_with_empty_adapters(self):
        self.assertIn("--fwd '' --rev ''", self.main)
        self.assertIn("raptgen-job train", self.main)
        self.assertIn("--local-out ${device}", self.main)

    def test_no_single_backslash_escapes_in_gstring_scripts(self):
        # Groovy turns \n and \t in a GString into real characters (see nextflow/main.nf history).
        for line in self.main.splitlines():
            if "printf" in line or "awk" in line:
                self.assertNotRegex(line, r"(?<!\\)\\[nt]", line)

    def test_template_matches_params(self):
        template = json.loads((HO / "parameter-template.json").read_text())
        block = self.config[self.config.index("params {"):self.config.index("process {")]
        declared = set(re.findall(r"^\s+([a-z_]+)\s+=", block, re.M))
        self.assertTrue(set(template) <= declared, set(template) - declared)
        self.assertFalse(template["raptgen_container"]["optional"])


class RunScriptTest(unittest.TestCase):
    def test_train_defaults(self):
        r = run_params()
        self.assertEqual(r.returncode, 0, r.stderr)
        p = json.loads(r.stdout)
        self.assertEqual((p["mode"], p["device"], p["input"], p["epochs"]), ("train", "cpu", "builtin:A_4R", 3))
        self.assertEqual(p["outdir"], "/mnt/workflow/pubdir")

    def test_trim_mode_needs_pipeline_and_primers(self):
        base = {"SAMPLESHEET_URI": "s3://example-bucket/inputs/samplesheet.tsv", "RAPTGEN_ROUND": "4"}
        self.assertNotEqual(run_params(**base).returncode, 0)
        r = run_params(**base, PIPELINE_IMAGE=FAKE_PIPE, FRONT_PRIMER="ACGT", BACK_PRIMER="TTGA")
        self.assertEqual(r.returncode, 0, r.stderr)
        p = json.loads(r.stdout)
        self.assertEqual(p["raptgen_round"], 4)
        self.assertNotIn("input", p)

    def test_bench_mode(self):
        r = run_params(MODE="bench", BENCH_DEVICES="cpu,cuda", RAPTGEN_IMAGE=FAKE_IMAGE.replace("cpu", "gpu"))
        self.assertEqual(r.returncode, 0, r.stderr)
        p = json.loads(r.stdout)
        self.assertEqual((p["bench_devices"], p["bench_epochs"], p["bench_min_counts"]), ("cpu,cuda", 2, "2 1"))

    def test_params_are_in_template(self):
        template = set(json.loads((HO / "parameter-template.json").read_text()))
        for env in ({}, {"MODE": "bench"}, {"SAMPLESHEET_URI": "s3://b/k.tsv", "RAPTGEN_ROUND": "0",
                                            "PIPELINE_IMAGE": FAKE_PIPE, "FRONT_PRIMER": "A", "BACK_PRIMER": "C"}):
            r = run_params(**env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertTrue(set(json.loads(r.stdout)) <= template)

    def test_rejects_bad_values(self):
        for env in ({"DEVICE": "tpu"}, {"RAPTGEN_IMAGE": "docker.io/library/python:3"}, {"EPOCHS": "0"},
                    {"INPUT": "s3://bucket/reads.fastq.gz"}, {"MODE": "bench", "BENCH_DEVICES": "gpu"},
                    {"RAPTGEN_IMAGE": FAKE_IMAGE.replace("us-west-2", "us-east-1")}):
            self.assertNotEqual(run_params(**env).returncode, 0, env)


class RaptgenJobLocalInputTest(unittest.TestCase):
    def test_local_file_is_used_in_place(self):
        job = load_job()
        with tempfile.TemporaryDirectory() as tmp:
            reads = Path(tmp) / "reads.fastq"
            reads.write_text("@r1\nACGT\n+\nIIII\n")
            path, source = job.stage_input(str(reads), tmp)
            self.assertEqual(path, reads.resolve())
            self.assertEqual(source, "file:reads.fastq")
            gz = Path(tmp) / "reads.fastq.gz"
            gz.write_bytes(b"\x1f\x8b")
            with self.assertRaises(SystemExit):
                job.stage_input(str(gz), tmp)
            with self.assertRaises(SystemExit):
                job.stage_input(str(Path(tmp) / "missing.fastq"), tmp)

    def test_adapters_must_come_in_pairs(self):
        job = load_job()
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(SystemExit) as ctx:
                job.main(["train", "--local-out", tmp, "--fwd", "ACGT"])
            self.assertIn("both --fwd and --rev", str(ctx.exception))
            with self.assertRaises(SystemExit) as ctx:
                job.main(["train", "--local-out", tmp, "--fwd", "AC-T", "--rev", ""])
            self.assertIn("only A, C, G, T or U", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
