package main

import (
	"fmt"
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
	for _, want := range []string{"CREATE FUNCTION ffs.link_guard_triggers() RETURNS INT", "SQL SECURITY DEFINER", "DEFINER = CURRENT_USER()",
		"EVENT_OBJECT_TABLE = 'linkedAccounts'",
		"(TRIGGER_NAME = 'ffs_link_guard' AND ACTION_TIMING = 'BEFORE' AND EVENT_MANIPULATION = 'INSERT' AND TRIM(ACTION_STATEMENT) = 'BEGIN\n",
		"(TRIGGER_NAME = 'ffs_link_guard_update' AND ACTION_TIMING = 'BEFORE' AND EVENT_MANIPULATION = 'UPDATE' AND TRIM(ACTION_STATEMENT) = 'BEGIN\n",
		"SIGNAL SQLSTATE ''45000'' SET MESSAGE_TEXT = ''" + errLinkRefused + "'';", "END IF;\n\tEND')"} {
		if !strings.Contains(linkGuardFunctionCreate, want) {
			t.Errorf("no %q in %s", want, linkGuardFunctionCreate)
		}
	}
	if strings.Count(linkGuardFunctionCreate, "IF NEW.uid <> OLD.uid") != 1 || strings.Count(linkGuardFunctionCreate, "TRIGGER_NAME = ") != 2 {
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
			linkGuardMissing: fmt.Sprintf("link guard missing (refuse, %d of its 2 triggers there): run fxa-policy again", n)}[c.want]
		if !strings.Contains(page, "Third-party sign-in") || !strings.Contains(page, value) {
			t.Errorf("%s with %d triggers: no %q on the configuration page", c.setting, n, value)
		}
	}
	// Kubernetes: the chart's value, the pod restarted (no fxa-policy, its init container)
	k := deployment{kind: "kubernetes", prefix: "ffs", release: "ffs"}
	if v := linkGuardValue(linkGuardMissing, 0, k); !strings.Contains(v, "restart the auth pod, its init container installs it again (") ||
		!strings.Contains(v, "rollout restart deployment/ffs-fxa-auth") || strings.Contains(v, "fxa-policy") {
		t.Errorf("kubernetes: %q", v)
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
