package main

import (
	"bytes"
	"fmt"
	"log"
	"os"
	"strings"
	"testing"
	"time"
)

// FXA_SSO_LINK_EXISTING: refuse (also empty) or allow, any case; anything else stops fxa-policy
func TestParseLinkExisting(t *testing.T) {
	for value, want := range map[string]string{"": "refuse", "refuse": "refuse", " Refuse ": "refuse", "allow": "allow", "ALLOW": "allow"} {
		if got, err := parseLinkExisting(value); err != nil || got != want {
			t.Errorf("%q: %q, %v", value, got, err)
		}
	}
	for _, value := range []string{"no", "deny", "true", "refuse,allow"} {
		if _, err := parseLinkExisting(value); err == nil || !strings.Contains(err.Error(), "FXA_SSO_LINK_EXISTING=\""+value+"\" is not valid: refuse") {
			t.Errorf("%q: %v", value, err)
		}
	}
}

// the triggers: dropped and made again with refuse, dropped with allow; on any providerId, for
// an account with a password only (the new-account path links an account with verifierSetAt
// 0); the insert trigger always, the update trigger when the row moves to another account.
// The admin UI's function in both modes
func TestLinkGuardSQL(t *testing.T) {
	drop, dropUpdate := "DROP TRIGGER IF EXISTS fxa.ffs_link_guard", "DROP TRIGGER IF EXISTS fxa.ffs_link_guard_update"
	dropFunction := "DROP FUNCTION IF EXISTS ffs.link_guard_triggers"
	if got := linkGuardSQL(linkExistingAllow); len(got) != 4 || got[0] != drop || got[1] != dropUpdate || got[2] != dropFunction || got[3] != linkGuardFunctionCreate {
		t.Errorf("allow: %q", got)
	}
	got := linkGuardSQL(linkExistingRefuse)
	if len(got) != 6 || got[0] != drop || got[1] != linkGuardCreate || got[2] != dropUpdate || got[3] != linkGuardUpdate || got[4] != dropFunction || got[5] != linkGuardFunctionCreate {
		t.Fatalf("refuse: %q", got)
	}
	for create, header := range map[string]string{
		linkGuardCreate: "CREATE TRIGGER fxa.ffs_link_guard BEFORE INSERT ON fxa.linkedAccounts FOR EACH ROW",
		linkGuardUpdate: "CREATE TRIGGER fxa.ffs_link_guard_update BEFORE UPDATE ON fxa.linkedAccounts FOR EACH ROW",
	} {
		if first, _, _ := strings.Cut(create, "\n"); first != header {
			t.Errorf("header: %s", first)
		}
		for _, want := range []string{
			"SELECT 1 FROM fxa.accounts WHERE uid = NEW.uid AND verifierSetAt > 0",
			"SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '" + errLinkRefused + "'",
		} {
			if !strings.Contains(create, want) {
				t.Errorf("no %q in %s", want, create)
			}
		}
		if strings.Contains(create, "providerId") {
			t.Errorf("the guard depends on the provider: %s", create)
		}
	}
	if strings.Contains(linkGuardCreate, "OLD.") || !strings.Contains(linkGuardUpdate, "IF NEW.uid <> OLD.uid AND EXISTS") {
		t.Errorf("the update trigger checks a row moved to another account only: %s", linkGuardUpdate)
	}
	if len(errLinkRefused) > 128 || strings.ContainsAny(errLinkRefused, "'\\") {
		t.Errorf("not a MESSAGE_TEXT: %q", errLinkRefused)
	}
	// the function counts the triggers as fxa-policy makes them: name, timing, event, body (its
	// quotes doubled), and the definer that made the function
	for _, want := range []string{"CREATE FUNCTION ffs.link_guard_triggers() RETURNS INT", "SQL SECURITY DEFINER", "AND DEFINER = CURRENT_USER())\n\t\t\tOR (",
		"(TRIGGER_SCHEMA = 'fxa' AND TRIGGER_NAME = 'ffs_link_guard' AND EVENT_OBJECT_SCHEMA = 'fxa' AND LOWER(EVENT_OBJECT_TABLE) = 'linkedaccounts' AND ACTION_TIMING = 'BEFORE' AND EVENT_MANIPULATION = 'INSERT' AND CAST(TRIM(ACTION_STATEMENT) AS BINARY) = CAST('BEGIN\n",
		"(TRIGGER_SCHEMA = 'fxa' AND TRIGGER_NAME = 'ffs_link_guard_update' AND EVENT_OBJECT_SCHEMA = 'fxa' AND LOWER(EVENT_OBJECT_TABLE) = 'linkedaccounts' AND ACTION_TIMING = 'BEFORE' AND EVENT_MANIPULATION = 'UPDATE' AND CAST(TRIM(ACTION_STATEMENT) AS BINARY) = CAST('BEGIN\n",
		"SIGNAL SQLSTATE ''45000'' SET MESSAGE_TEXT = ''" + errLinkRefused + "'';", "END IF;\n\tEND' AS BINARY) AND DEFINER = CURRENT_USER()"} {
		if !strings.Contains(linkGuardFunctionCreate, want) {
			t.Errorf("no %q in %s", want, linkGuardFunctionCreate)
		}
	}
	if strings.Count(linkGuardFunctionCreate, "IF NEW.uid <> OLD.uid") != 1 || strings.Count(linkGuardFunctionCreate, "TRIGGER_NAME = ") != 2 ||
		strings.Count(linkGuardFunctionCreate, "DEFINER = CURRENT_USER()") != 2 {
		t.Errorf("not both bodies: %s", linkGuardFunctionCreate)
	}
	if sqlText("it's") != "'it''s'" {
		t.Error(sqlText("it's"))
	}
	if !strings.Contains(strings.Join(fxaAdminGrants, "\n"), "GRANT EXECUTE ON FUNCTION ffs.link_guard_triggers TO 'ffs_admin'@'%'") {
		t.Error("ffs_admin cannot run ffs.link_guard_triggers")
	}
}

// fxa-policy's statements: the policy as ADMIN_ACCESS_EXTERNAL says, then the guard, in both
// modes; the stand-ins of missing procedures leave the triggers alone
func TestStartSQLLinkGuard(t *testing.T) {
	for _, external := range []bool{false, true} {
		policy := fxaPolicySQLFor(external)
		for _, mode := range []string{linkExistingRefuse, linkExistingAllow} {
			got := fxaStartSQL(external, mode)
			guard := linkGuardSQL(mode)
			if len(got) != len(policy)+len(guard) || strings.Join(got[:len(policy)], "\x00") != strings.Join(policy, "\x00") ||
				strings.Join(got[len(policy):], "\x00") != strings.Join(guard, "\x00") {
				t.Errorf("external %v, %s: %d statements", external, mode, len(got))
			}
			stmts := policySQL(got, []string{"fxa.deleteAccount_24", "fxa.revokeAccountTokens_1"})
			if strings.Join(stmts[len(stmts)-len(guard):], "\x00") != strings.Join(guard, "\x00") {
				t.Errorf("external %v, %s: the guard changed by the stand-ins", external, mode)
			}
		}
		if strings.Join(fxaPolicySQLFor(external), "\x00") != strings.Join(policy, "\x00") {
			t.Errorf("external %v: fxaStartSQL changed the policy's statements", external)
		}
	}
}

// the triggers fxa-policy may leave alone: each DROP TRIGGER IF EXISTS followed by the CREATE
// TRIGGER of the same name, the sign-up policy's and the link guard's; nothing else
func TestReplacedTrigger(t *testing.T) {
	stmts := fxaStartSQL(false, linkExistingRefuse)
	var found []string
	for i := range stmts {
		if d, ok := replacedTrigger(stmts, i); ok {
			found = append(found, d.schema+"."+d.name+" "+d.timing+" "+d.event+" "+d.table)
			if !strings.HasPrefix(d.body, "BEGIN") || !strings.HasSuffix(d.body, "END") {
				t.Errorf("%s: body %q", d.name, d.body)
			}
		}
	}
	want := "fxa.ffs_signup_policy BEFORE INSERT accounts,fxa.ffs_link_guard BEFORE INSERT linkedAccounts,fxa.ffs_link_guard_update BEFORE UPDATE linkedAccounts"
	if strings.Join(found, ",") != want {
		t.Errorf("triggers: %q", found)
	}
	for _, stmts := range [][]string{
		{"DROP TRIGGER IF EXISTS fxa.other", linkGuardCreate}, // another name
		{"DROP TRIGGER IF EXISTS fxa.ffs_link_guard"},         // allow: the DROP alone
		{"DROP TRIGGER IF EXISTS fxa.ffs_link_guard", "DROP TRIGGER IF EXISTS fxa.ffs_link_guard_update"},
		{"DROP TRIGGER IF EXISTS fxa.ffs_link_guard", strings.Replace(linkGuardCreate, " ON fxa.", " ON ffs.", 1)}, // on another schema
	} {
		if d, ok := replacedTrigger(stmts, 0); ok {
			t.Errorf("%q: %v", stmts, d)
		}
	}
}

// the admin UI: the link guard's state from FXA_SSO_LINK_EXISTING (as fxa-policy's) and
// ffs.link_guard_triggers(), on the configuration page and, when not refuse, in the attention list
func TestLinkGuardShown(t *testing.T) {
	for _, c := range []struct {
		setting string
		n       int64
		want    string
	}{
		{linkExistingRefuse, 2, linkGuardOn}, {linkExistingRefuse, 1, linkGuardMissing}, {linkExistingRefuse, 0, linkGuardMissing},
		{linkExistingAllow, 0, linkGuardOff}, {linkExistingAllow, 2, linkGuardPending}, {linkExistingAllow, 1, linkGuardPending},
	} {
		n := c.n
		f := &fakeFxa{linkTriggers: &n}
		got, err := f.db("").LinkGuardTriggers(t.Context())
		if err != nil || got != int(n) {
			t.Fatalf("%d triggers: %d, %v", n, got, err)
		}
		state := linkGuardState(c.setting, got)
		if state != c.want {
			t.Errorf("%s with %d triggers: %q, not %q", c.setting, n, state, c.want)
		}
		list := needsAttention(attentionInput{fxa: true, linkGuard: state, linkGuardTriggers: got, pruneLastRan: time.Now()})
		var texts []string
		for _, a := range list {
			texts = append(texts, a.Text)
		}
		joined := strings.Join(texts, "\n")
		switch c.want {
		case linkGuardOn:
			if strings.Contains(joined, "link") {
				t.Errorf("refuse: %q", joined)
			}
		case linkGuardOff:
			if !strings.Contains(joined, "(FXA_SSO_LINK_EXISTING=allow)") || list[0].Href != "/config#accounts" || strings.Contains(joined, "missing") {
				t.Errorf("allow: %v", list)
			}
		case linkGuardMissing:
			want := fmt.Sprintf("Link guard missing: FXA_SSO_LINK_EXISTING=refuse, but %d of its 2 triggers", n)
			if !strings.Contains(joined, want) || !strings.Contains(joined, "run fxa-policy again (docker compose run --rm fxa-policy") ||
				strings.Contains(joined, "=allow") || list[0].Href != "/config#accounts" {
				t.Errorf("refuse with %d triggers: %q", n, joined)
			}
		case linkGuardPending:
			if !strings.Contains(joined, "FXA_SSO_LINK_EXISTING=allow is not applied yet") || !strings.Contains(joined, "run fxa-policy again") {
				t.Errorf("allow with %d triggers: %q", n, joined)
			}
		}
		// the configuration page
		page := configPage(t, true, func(a *App, f *fakeFxa) { a.linkExisting, f.linkTriggers = c.setting, &n })
		value := map[string]string{linkGuardOn: "refuse: never linked to an account that has a password",
			linkGuardOff: "allow: linked to the account of the email", linkGuardPending: "allow, not applied yet",
			linkGuardMissing: fmt.Sprintf("link guard missing (refuse, but %d of its 2 triggers on fxa.linkedAccounts are there as they should be): run fxa-policy again", n)}[c.want]
		if !strings.Contains(page, "Third-party sign-in") || !strings.Contains(page, value) {
			t.Errorf("%s with %d triggers: no %q on the configuration page", c.setting, n, value)
		}
	}
	// Kubernetes: the chart's value, the pod restarted (no fxa-policy, its init container)
	k := deployment{kind: "kubernetes", prefix: "ffs", release: "ffs"}
	for _, state := range []string{linkGuardMissing, linkGuardPending} {
		if v := linkGuardValue(state, 0, k); !strings.Contains(v, "restart the auth pod, its init container applies the setting again (") ||
			!strings.Contains(v, "rollout restart deployment/ffs-fxa-auth") || strings.Contains(v, "fxa-policy") || strings.Contains(v, "installs") {
			t.Errorf("kubernetes %s: %q", state, v)
		}
	}
	for state, want := range map[string]string{linkGuardOff: "(fxa.sso.linkExisting=allow)", linkGuardMissing: "fxa.sso.linkExisting=refuse, but 0 of"} {
		list := needsAttention(attentionInput{fxa: true, linkGuard: state, deployment: k, pruneLastRan: time.Now()})
		if len(list) == 0 || !strings.Contains(list[0].Text, want) || strings.Contains(list[0].Text, "fxa-policy") {
			t.Errorf("kubernetes %s: %v", state, list)
		}
	}
	// the setting: as fxa-policy reads it, an invalid one checked as refuse
	for value, want := range map[string]string{"": linkExistingRefuse, " Allow ": linkExistingAllow, "refuse": linkExistingRefuse, "sometimes": linkExistingRefuse} {
		if got := linkExistingSetting(value); got != want {
			t.Errorf("FXA_SSO_LINK_EXISTING=%q: %q", value, got)
		}
	}
}

// the admin UI before fxa-policy made its function (a rollout, an older ffs restored): not an
// error, the link guard missing with refuse, allow not applied yet with allow
func TestLinkGuardFunctionMissing(t *testing.T) {
	// 1370 as ffs_admin has it (no privilege on ffs.*), 1305 for a user with EXECUTE on ffs.*
	for _, code := range []uint16{1370, 1305} {
		f := &fakeFxa{linkFunctionErr: code}
		n, err := f.db("").LinkGuardTriggers(t.Context())
		if err != nil || n != linkGuardUnknown {
			t.Fatalf("%d: %d, %v", code, n, err)
		}
		if linkGuardState(linkExistingRefuse, n) != linkGuardMissing || linkGuardState(linkExistingAllow, n) != linkGuardPending {
			t.Errorf("%d: refuse: %s, allow: %s", code, linkGuardState(linkExistingRefuse, n), linkGuardState(linkExistingAllow, n))
		}
		page := configPage(t, true, func(_ *App, f *fakeFxa) { f.linkFunctionErr = code })
		if !strings.Contains(page, "link guard missing (refuse, but its check (the function ffs.link_guard_triggers) is not in the accounts database yet, or the admin UI may not run it yet): run fxa-policy again") ||
			strings.Contains(page, fmt.Sprint(code)) || strings.Contains(page, "does not exist") || strings.Contains(page, "denied") {
			t.Errorf("%d: the configuration page without the function", code)
		}
	}
	list := needsAttention(attentionInput{fxa: true, linkGuard: linkGuardMissing, linkGuardTriggers: linkGuardUnknown, pruneLastRan: time.Now()})
	if len(list) == 0 || !strings.Contains(list[0].Text, "Link guard missing: FXA_SSO_LINK_EXISTING=refuse, but its check (the function ffs.link_guard_triggers) is not in the accounts database yet, or the admin UI may not run it yet") ||
		!strings.Contains(list[0].Text, "run fxa-policy again") {
		t.Errorf("%v", list)
	}
	// allow with the check unknown: not said to refuse
	page := configPage(t, true, func(a *App, f *fakeFxa) { a.linkExisting, f.linkFunctionErr = linkExistingAllow, 1370 })
	if !strings.Contains(page, "allow, not applied yet as far as the admin UI can tell (its check (the function ffs.link_guard_triggers) is not in the accounts database yet, or the admin UI may not run it yet): run fxa-policy again") ||
		strings.Contains(page, "still refuse") {
		t.Error("allow without the function: the configuration page")
	}
	list = needsAttention(attentionInput{fxa: true, linkGuard: linkGuardPending, linkGuardTriggers: linkGuardUnknown, pruneLastRan: time.Now()})
	if len(list) == 0 || !strings.Contains(list[0].Text, "FXA_SSO_LINK_EXISTING=allow is not applied yet (as far as the admin UI can tell: its check") || strings.Contains(list[0].Text, "still refuse") {
		t.Errorf("allow without the function: %v", list)
	}
	list = needsAttention(attentionInput{fxa: true, linkGuard: linkGuardPending, linkGuardTriggers: 2, pruneLastRan: time.Now()})
	if len(list) == 0 || !strings.Contains(list[0].Text, "(the link guard's triggers still refuse)") {
		t.Errorf("allow with both triggers: %v", list)
	}
	// logged once per error, with what the database said (the user it names)
	var buf bytes.Buffer
	log.SetOutput(&buf)
	defer log.SetOutput(os.Stderr)
	db := (&fakeFxa{linkFunctionErr: 1370}).db("")
	for range 3 {
		if n, err := db.LinkGuardTriggers(t.Context()); err != nil || n != linkGuardUnknown {
			t.Fatal(n, err)
		}
	}
	if got := buf.String(); strings.Count(got, "the link guard's check (ffs.link_guard_triggers): Error 1370") != 1 || !strings.Contains(got, "'ffs_admin'@'%'") {
		t.Errorf("logged: %q", got)
	}
	// any other error stays one
	f := &fakeFxa{linkFunctionErr: 1045}
	if _, err := f.db("").LinkGuardTriggers(t.Context()); err == nil {
		t.Error("error 1045 taken as the function missing")
	}
}

// fxa-policy and the admin UI's function compare a trigger the same way: the condition of
// unchangedTrigger, its placeholders filled, is the function's
func TestTriggerMatchShared(t *testing.T) {
	for _, create := range []string{linkGuardCreate, linkGuardUpdate} {
		tr, ok := replacedTrigger([]string{"DROP TRIGGER IF EXISTS " + strings.Fields(create)[2], create}, 0)
		if !ok {
			t.Fatal(create)
		}
		var args []string
		where := triggerMatch(tr, func(v string) string { args = append(args, v); return "?" })
		for _, a := range args {
			where = strings.Replace(where, "?", sqlText(a), 1)
		}
		if where != linkGuardMatch(create) || !strings.Contains(linkGuardFunctionCreate, "("+where+")") {
			t.Errorf("%s: %s", tr.name, where)
		}
		if !strings.Contains(where, "LOWER(EVENT_OBJECT_TABLE) = 'linkedaccounts'") || strings.HasPrefix(tr.body, "\n") || strings.HasSuffix(tr.body, "\n") {
			t.Errorf("%s: the table without case, the body trimmed: %s", tr.name, where)
		}
	}
}

// fxa-policy's last check: with refuse, the function counts both triggers, otherwise a warning
// (never an error: the accounts start, the guard is there)
func TestCheckLinkGuard(t *testing.T) {
	for _, c := range []struct {
		mode string
		n    int64
		warn bool
	}{{linkExistingRefuse, 2, false}, {linkExistingRefuse, 1, true}, {linkExistingRefuse, 0, true}, {linkExistingAllow, 0, false}, {linkExistingAllow, 2, false}} {
		n := c.n
		f := &fakeFxa{linkTriggers: &n}
		w := checkLinkGuard(t.Context(), f.db("").db, c.mode)
		if (w != "") != c.warn || (w != "" && !strings.Contains(w, fmt.Sprintf("WARNING: the link guard: its triggers are installed, but ffs.link_guard_triggers() counts %d of 2, so the admin UI will show \"link guard missing\" for it; run fxa-policy again", n))) {
			t.Errorf("%s with %d: %q", c.mode, n, w)
		}
	}
	for _, code := range []uint16{1370, 1305} {
		w := checkLinkGuard(t.Context(), (&fakeFxa{linkFunctionErr: code}).db("").db, linkExistingRefuse)
		if !strings.Contains(w, "WARNING: the link guard: its triggers are installed, but ffs.link_guard_triggers() cannot be run (Error "+fmt.Sprint(code)) {
			t.Errorf("without the function (%d): %q", code, w)
		}
	}
}
