#!/usr/bin/env python3
"""Self-test of db/mysql/repair/avatar-restore.sh and avatar-owners.awk, no database:
python3 -I tests/test_avatar_restore.py

avatar-restore.sh: a uid, id or base malformed, of several lines (a line-by-line check passed
those once, with GNU grep), missing or given twice is refused: nothing for the client, exit 2;
what it takes reaches the SQL only as hex. avatar-owners.awk: a statement on
fxa_profile.avatars over several lines is reported. Run in the docs checks, on Linux (sh: dash)."""

import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPAIR = Path(__file__).resolve().parent.parent / "db" / "mysql" / "repair"
SCRIPT = REPAIR / "avatar-restore.sh"
UID = "0123456789abcdef0123456789abcdef"
ID = "fedcba9876543210fedcba9876543210"
BASE = "https://profile.example.com"
SQL = "'; SELECT 0x494E4A4543544544 AS injected; -- "


def restore(*args, sh="sh", env=None):
    r = subprocess.run([*([sh] if isinstance(sh, str) else sh), str(SCRIPT), *args], capture_output=True, env=env, timeout=10)
    return subprocess.CompletedProcess(r.args, r.returncode, r.stdout.decode(), r.stderr.decode())


class Refused(unittest.TestCase):
    def assertRefused(self, *args):
        r = restore(*args)
        self.assertEqual((r.returncode, r.stdout), (2, ""), (args, r.stderr))
        self.assertTrue(r.stderr.startswith("avatar-restore: "), r.stderr)

    def test_several_lines(self):
        self.assertRefused("--uid", UID + "\n" + SQL, "--id", ID, "--base", BASE)
        self.assertRefused("--uid", UID, "--id", ID + "\n" + SQL, "--base", BASE)
        self.assertRefused("--uid", UID, "--id", ID, "--base", BASE + "\nx")
        self.assertRefused("--uid", UID + "\n", "--id", ID, "--base", BASE)
        self.assertRefused("--uid", UID, "--id", ID, "--base", BASE + "/\n")
        self.assertRefused("--uid", "\n" + UID, "--id", ID, "--base", BASE)
        self.assertRefused("--emails", UID, UID + "\n" + SQL)

    def test_malformed(self):
        self.assertRefused("--uid", UID[:-1], "--id", ID, "--base", BASE)
        self.assertRefused("--uid", UID, "--id", ID + "0", "--base", BASE)
        self.assertRefused("--uid", "g" * 32, "--id", ID, "--base", BASE)
        self.assertRefused("--uid", "", "--id", ID, "--base", BASE)
        self.assertRefused("--uid", UID, "--id", ID, "--base", "httpx://profile.example.com")
        self.assertRefused("--uid", UID, "--id", ID, "--base", "https:// profile.example.com")
        self.assertRefused("--id", ID, "--base", BASE)
        self.assertRefused("--uid", UID, "--id", ID)
        self.assertRefused("--uid", UID, "--id")
        self.assertRefused("--nope", "x")
        # no email: the admin finds the uid with avatar-owners.sh and --emails
        self.assertRefused("--email", "a@example.com", "--id", ID, "--base", BASE)
        self.assertRefused("--email-file", "-", "--id", ID, "--base", BASE)
        self.assertRefused("--emails")
        self.assertRefused("--emails", "a@example.com")
        self.assertRefused("--emails", UID, UID[:-1])

    def test_twice(self):
        self.assertRefused("--uid", UID, "--uid", UID.upper(), "--id", ID, "--base", BASE)
        self.assertRefused("--uid", UID, "--id", ID, "--id", ID, "--base", BASE)
        self.assertRefused("--uid", UID, "--id", ID, "--base", BASE, "--base", BASE)

    def test_locale(self):
        # the checks are on bytes: in a UTF-8 locale bash's [a-f] can match an á. Bash 5 hides
        # it with globasciiranges on by default: off here (+O), in a locale where [a-f] then
        # matches an á, so without the script's LC_ALL=C this fails on bash 5 too
        import shutil
        bash = shutil.which("bash")
        if not bash:
            self.skipTest("no bash")
        # (bash < 4.3 has no such option, and its ranges are the locale's anyway)
        opts = ["+O", "globasciiranges"]
        if subprocess.run([bash, *opts, "-c", "true"], capture_output=True).stderr:
            opts = []
        for loc in ("en_US.UTF-8", "C.UTF-8"):
            env = {"LC_ALL": loc, "PATH": "/usr/bin:/bin"}
            probe = subprocess.run([bash, *opts, "-c", "case \u00e1 in [a-f]) echo match ;; esac"],
                                   capture_output=True, text=True, env=env)
            if probe.stdout.strip() == "match":
                break
        else:
            self.skipTest("no locale where bash's [a-f] matches an \u00e1")
        for args in [("--uid", "\u00e1" * 32, "--id", ID, "--base", BASE), ("--emails", "\u00e1" * 32)]:
            r = restore(*args, sh=[bash, *opts], env=env)
            self.assertEqual((r.returncode, r.stdout), (2, ""), r.stderr)


class Taken(unittest.TestCase):
    def test_restore_as_hex(self):
        for base in [BASE, "HTTP://Profile.Example.com/x/"]:
            r = restore("--uid", UID.upper(), "--id", ID, "--base", base)
            self.assertEqual(r.returncode, 0, r.stderr)
            line, rest = r.stdout.split("\n", 1)
            self.assertEqual(rest, (REPAIR / "avatar-restore.sql").read_text())
            self.assertNotIn("'", re.sub(r"X'[0-9a-f]*'", "", line), line)
            values = dict((n, bytes.fromhex(h).decode())
                          for n, h in re.findall(r"@(\w+) = CONVERT\(X'([0-9a-f]*)' USING utf8mb4\)", line))
            self.assertEqual(values, {"uid": UID.upper(), "id": ID, "base": base})

    def test_emails(self):
        # only hex uids, as X'<hex>': the verified emails of each, nothing written
        r = restore("--emails", UID, UID.upper(), ID)
        self.assertEqual(r.returncode, 0, r.stderr)
        line = r.stdout.strip()
        self.assertEqual(len(r.stdout.splitlines()), 1)
        self.assertTrue(line.startswith("SELECT ") and "fxa.emails" in line and "isVerified = 1" in line, line)
        self.assertEqual(re.findall(r"X'([0-9A-Fa-f]*)'", line), [UID, UID.upper(), ID])
        self.assertNotIn("'", re.sub(r"X'[0-9A-Fa-f]*'|'(primary|secondary)'", "", line), line)


class Owners(unittest.TestCase):
    def bad(self, log):
        with tempfile.TemporaryDirectory() as d:
            bad = Path(d) / "bad"
            bad.write_text("")
            subprocess.run(["awk", "-v", f"bad={bad}", "-f", str(REPAIR / "avatar-owners.awk")],
                           input=log, capture_output=True, text=True, env={"LC_ALL": "C"}, check=True)
            return bad.read_text().split()

    HEAD = "# at 4\n#261227 12:00:00 server id 1  end_log_pos 100 CRC32 0x0\tQuery\tthread_id=1\nSET TIMESTAMP=1/*!*/;\nuse `fxa_profile`/*!*/;\n"

    def test_statement_over_lines(self):
        self.assertEqual(self.bad(self.HEAD + "DELETE\nFROM avatars WHERE id = 1\n/*!*/;\n"), ["statement"])
        self.assertEqual(self.bad(self.HEAD + "DELETE FROM avatars WHERE id = 1\n/*!*/;\n"), ["statement"])

    def test_other_tables(self):
        self.assertEqual(self.bad(self.HEAD + "INSERT\nINTO avatar_providers VALUES (1)\n/*!*/;\n# at 300\nFROM avatars\n"), [])


if __name__ == "__main__":
    unittest.main()
