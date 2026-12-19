package main

import (
	"strings"
	"testing"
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

// the trigger: dropped at every start, made again with refuse only, on any providerId, for an
// account with a password only (the new-account path links an account with verifierSetAt 0)
func TestLinkGuardSQL(t *testing.T) {
	drop := "DROP TRIGGER IF EXISTS fxa.ffs_link_guard"
	if got := linkGuardSQL(linkExistingAllow); len(got) != 1 || got[0] != drop {
		t.Errorf("allow: %q", got)
	}
	got := linkGuardSQL(linkExistingRefuse)
	if len(got) != 2 || got[0] != drop || got[1] != linkGuardCreate {
		t.Fatalf("refuse: %q", got)
	}
	header, _, _ := strings.Cut(linkGuardCreate, "\n")
	if header != "CREATE TRIGGER fxa.ffs_link_guard BEFORE INSERT ON fxa.linkedAccounts FOR EACH ROW" {
		t.Errorf("header: %s", header)
	}
	for _, want := range []string{
		"SELECT 1 FROM fxa.accounts WHERE uid = NEW.uid AND verifierSetAt > 0",
		"SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = '" + errLinkRefused + "'",
	} {
		if !strings.Contains(linkGuardCreate, want) {
			t.Errorf("no %q in %s", want, linkGuardCreate)
		}
	}
	if strings.Contains(linkGuardCreate, "providerId") {
		t.Error("the guard depends on the provider")
	}
	if len(errLinkRefused) > 128 || strings.ContainsAny(errLinkRefused, "'\\") {
		t.Errorf("not a MESSAGE_TEXT: %q", errLinkRefused)
	}
}

// fxa-policy's statements: the policy as ADMIN_ACCESS_EXTERNAL says, then the guard, in both
// modes; the stand-ins of missing procedures leave the trigger alone
func TestStartSQLLinkGuard(t *testing.T) {
	for _, external := range []bool{false, true} {
		policy := fxaPolicySQLFor(external)
		for mode, guard := range map[string]int{linkExistingRefuse: 2, linkExistingAllow: 1} {
			got := fxaStartSQL(external, mode)
			if len(got) != len(policy)+guard || strings.Join(got[:len(policy)], "\x00") != strings.Join(policy, "\x00") ||
				strings.Join(got[len(policy):], "\x00") != strings.Join(linkGuardSQL(mode), "\x00") {
				t.Errorf("external %v, %s: %d statements", external, mode, len(got))
			}
			if mode == linkExistingRefuse {
				stmts := policySQL(got, []string{"fxa.deleteAccount_24", "fxa.revokeAccountTokens_1"})
				if stmts[len(stmts)-1] != linkGuardCreate {
					t.Errorf("external %v: the guard changed by the stand-ins", external)
				}
			}
		}
		if strings.Join(fxaPolicySQLFor(external), "\x00") != strings.Join(policy, "\x00") {
			t.Errorf("external %v: fxaStartSQL changed the policy's statements", external)
		}
	}
}
