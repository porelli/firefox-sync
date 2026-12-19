package main

import (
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
	for _, want := range []string{"CREATE FUNCTION ffs.link_guard_triggers() RETURNS INT", "SQL SECURITY DEFINER", "TRIGGER_NAME IN ('ffs_link_guard', 'ffs_link_guard_update')"} {
		if !strings.Contains(linkGuardFunctionCreate, want) {
			t.Errorf("no %q in %s", want, linkGuardFunctionCreate)
		}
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

// the admin UI: the link guard's state from ffs.link_guard_triggers(), on the configuration page and,
// when not refuse, in the attention list
func TestLinkGuardShown(t *testing.T) {
	for n, want := range map[int64]string{2: linkGuardOn, 0: linkGuardOff, 1: linkGuardPartial} {
		n := n
		f := &fakeFxa{linkTriggers: &n}
		guard, err := f.db("").LinkGuard(t.Context())
		if err != nil || guard != want {
			t.Errorf("%d triggers: %q, %v", n, guard, err)
		}
		list := needsAttention(attentionInput{fxa: true, linkGuard: guard, pruneLastRan: time.Now()})
		var texts []string
		for _, a := range list {
			texts = append(texts, a.Text)
		}
		joined := strings.Join(texts, "\n")
		switch want {
		case linkGuardOn:
			if strings.Contains(joined, "link") {
				t.Errorf("refuse: %q", joined)
			}
		case linkGuardOff:
			if !strings.Contains(joined, "(FXA_SSO_LINK_EXISTING=allow)") || list[0].Href != "/config#accounts" {
				t.Errorf("allow: %v", list)
			}
		case linkGuardPartial:
			if !strings.Contains(joined, "incomplete") || !strings.Contains(joined, "docker compose run --rm fxa-policy") {
				t.Errorf("partial: %q", joined)
			}
		}
	}
	k := deployment{kind: "kubernetes", prefix: "ffs", release: "ffs"}
	if v := linkGuardValue(linkGuardPartial, k); !strings.Contains(v, "rollout restart deployment/ffs-fxa-auth") {
		t.Errorf("kubernetes: %q", v)
	}
	list := needsAttention(attentionInput{fxa: true, linkGuard: linkGuardOff, deployment: k, pruneLastRan: time.Now()})
	if len(list) == 0 || !strings.Contains(list[0].Text, "(fxa.sso.linkExisting=allow)") {
		t.Errorf("kubernetes allow: %v", list)
	}
	// the configuration page, as the database has it
	for n, want := range map[int64]string{2: "refuse: never linked to an account that has a password", 0: "allow: linked to the account of the email"} {
		n := n
		page := configPage(t, true, func(_ *App, f *fakeFxa) { f.linkTriggers = &n })
		if !strings.Contains(page, "Third-party sign-in") || !strings.Contains(page, want) {
			t.Errorf("%d triggers: no %q on the configuration page", n, want)
		}
	}
}
