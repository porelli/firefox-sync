#!/usr/bin/env python3
"""Unit tests of .github/scripts/syncstorage-rs-build.py: the cache mounts it drops from
upstream's Dockerfile, the release profile (stripped, or full debug info with SYNC_DEBUG_BUILD=1)
and the wheels' bind mount, on fixtures, no network.

Usage: python3 tests/test_syncstorage_rs_build.py [-v]
"""

import importlib.util
import os
import tempfile
import unittest
from unittest.mock import patch

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("syncstorage_rs_build", os.path.join(ROOT, ".github", "scripts", "syncstorage-rs-build.py"))
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)

# as upstream's Dockerfile has them (0.24.0)
UPSTREAM = """COPY --from=planner /app/recipe.json recipe.json

RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \\
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \\
    --mount=type=cache,target=/app/target,sharing=locked \\
    set -x && \\
    cargo chef cook --release --recipe-path recipe.json

RUN --mount=type=cache,target=/app/target,sharing=locked \\
    cargo install --path ./syncserver --locked --root /app
"""


class DropCacheMounts(unittest.TestCase):
    def test_upstream(self):
        text, count = build.drop_cache_mounts(UPSTREAM)
        self.assertEqual(count, 4)
        self.assertEqual(text, """COPY --from=planner /app/recipe.json recipe.json

RUN set -x && \\
    cargo chef cook --release --recipe-path recipe.json

RUN cargo install --path ./syncserver --locked --root /app
""")

    def test_same_line_and_field_order(self):
        text, count = build.drop_cache_mounts("RUN --mount=target=/app/target,type=cache cargo build\n")
        self.assertEqual((text, count), ("RUN cargo build\n", 1))

    def test_other_mounts_kept(self):
        line = "RUN --mount=type=secret,id=token --mount=type=bind,source=x,target=/x make\n"
        self.assertEqual(build.drop_cache_mounts(line), (line, 0))
        self.assertEqual(build.drop_cache_mounts("RUN --mount=type=cache,target=/c --mount=type=secret,id=t make\n"),
                         ("RUN --mount=type=secret,id=t make\n", 1))


class ReleaseProfile(unittest.TestCase):
    text = "FROM chef AS planner\nRUN prepare\nFROM chef AS builder\nARG X\nFROM debian\nLABEL x=y\n"

    def test_stripped_first_in_the_builder_stage_once(self):
        stripped = build.release_profile(self.text, False)
        self.assertEqual(stripped, "FROM chef AS planner\nRUN prepare\nFROM chef AS builder\n"
                                   "ENV CARGO_PROFILE_RELEASE_STRIP=debuginfo\nARG X\nFROM debian\nLABEL x=y\n")
        self.assertEqual(build.release_profile(stripped, False), stripped)

    def test_debug_full_debug_info_and_backtraces(self):
        debug = build.release_profile(self.text, True)
        self.assertEqual(debug, "FROM chef AS planner\nRUN prepare\nFROM chef AS builder\n"
                                "ENV CARGO_PROFILE_RELEASE_DEBUG=full CARGO_PROFILE_RELEASE_STRIP=none\nARG X\n"
                                "FROM debian\nENV RUST_BACKTRACE=1\nLABEL x=y\n")
        self.assertNotIn("STRIP=debuginfo", debug)
        self.assertEqual(build.release_profile(debug, True), debug)

    def test_no_builder_stage(self):
        for debug in (False, True):
            self.assertIsNone(build.release_profile("FROM rust\nRUN cargo build\n", debug))


# as upstream's runtime stage installs the wheels (0.25.2), shortened
class WheelMount(unittest.TestCase):
    copy = "COPY --from=builder /app/wheels /tmp/wheels\n"
    pip = ("pip3 install --break-system-packages --no-index --find-links=/tmp/wheels -r /app/requirements.txt && \\\n"
           "    if [ -f extra.txt ]; then \\\n"
           "        pip3 install --no-index --find-links=/tmp/wheels -r extra.txt; \\\n"
           "    fi && \\\n")
    install = "RUN " + pip + "    rm -rf /tmp/wheels /root/.cache/pip\n"

    def test_only_the_install_mounts_the_wheels(self):
        setup = "RUN groupadd app\n"
        self.assertEqual(build.mount_wheels(self.copy + setup + self.install),
                         setup + "RUN --mount=type=bind,from=builder,source=/app/wheels,target=/tmp/wheels "
                         + self.pip + "    rm -rf /root/.cache/pip\n")

    def test_changed_consumers_keep_upstream_copy(self):
        for dockerfile in (self.copy, self.install, self.copy + self.install + "RUN ls /tmp/wheels\n",
                           self.copy + self.install.replace("rm -rf", "ls")):
            with self.subTest(dockerfile=dockerfile):
                self.assertEqual(build.mount_wheels(dockerfile), dockerfile)

    def prepare(self, debug):
        """The Dockerfile's builder and runtime stages after main()."""
        with tempfile.TemporaryDirectory() as checkout:
            path = os.path.join(checkout, "Dockerfile")
            with open(path, "w") as f:
                f.write("FROM chef AS builder\nRUN cargo install\nFROM debian\n" + self.copy + self.install)
            env = {"SERVICE_TAG": "0.25.2", "SERVICE_REPOSITORY_NAME": "mozilla-services/syncstorage-rs",
                   "BUILD_URL": "local", "SYNC_DEBUG_BUILD": "1" if debug else ""}
            with patch.dict(os.environ, env), patch.object(build.subprocess, "run") as git:
                git.return_value.stdout = "test-commit\n"
                self.assertEqual(build.main([checkout]), 0)
            with open(path) as f:
                return f.read().split("FROM debian\n")

    def test_main_without_cargo_cache_mounts(self):
        builder, runtime = self.prepare(debug=False)
        self.assertIn("ENV CARGO_PROFILE_RELEASE_STRIP=debuginfo\n", builder)
        self.assertNotIn("CARGO_PROFILE", runtime)
        self.assertNotIn("RUST_BACKTRACE", runtime)
        self.assertNotIn(self.copy, runtime)
        self.assertIn("from=builder,source=/app/wheels,target=/tmp/wheels", runtime)

    def test_main_debug_build(self):
        builder, runtime = self.prepare(debug=True)
        self.assertIn("ENV CARGO_PROFILE_RELEASE_DEBUG=full CARGO_PROFILE_RELEASE_STRIP=none\n", builder)
        self.assertNotIn("STRIP=debuginfo", builder)
        self.assertTrue(runtime.startswith("ENV RUST_BACKTRACE=1\n"))
        self.assertIn("from=builder,source=/app/wheels,target=/tmp/wheels", runtime)

if __name__ == "__main__":
    unittest.main()
