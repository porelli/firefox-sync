package main

import (
	"database/sql"
	"os"
	"slices"
	"testing"
)

// TestSyncDBCollations: the admin UI's queries and calls of the allowlist and of the node load,
// on a MariaDB or MySQL database whose collations differ from one another (the database's,
// upstream's users and nodes, the allowlist's tables), as tests/collation.sh prepares it:
// FFS_TEST_SYNC_DSN its DSN (go-sql-driver), FFS_TEST_SYNC_LISTED the uid of an allowed account
// that syncs, FFS_TEST_SYNC_REFUSED one that was refused, FFS_TEST_SYNC_NODE the node's URL as
// another case and with a trailing /. Skipped without them (go test ./... in admin.yml)
func TestSyncDBCollations(t *testing.T) {
	dsn, listed, refused, node := os.Getenv("FFS_TEST_SYNC_DSN"), os.Getenv("FFS_TEST_SYNC_LISTED"),
		os.Getenv("FFS_TEST_SYNC_REFUSED"), os.Getenv("FFS_TEST_SYNC_NODE")
	if dsn == "" {
		t.Skip("FFS_TEST_SYNC_DSN is not set: tests/collation.sh runs this on a server")
	}
	db, err := sql.Open("mysql", dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	s, ctx := &SyncDB{db: db}, t.Context()
	if on, err := s.AllowlistOn(ctx); err != nil || !on {
		t.Fatalf("AllowlistOn: %v, %v", on, err)
	}
	allowed := func() []AllowedAccount {
		t.Helper()
		list, err := s.AllowedAccounts(ctx)
		if err != nil {
			t.Fatalf("AllowedAccounts: %v", err)
		}
		return list
	}
	refusals := func() []RefusedAccount {
		t.Helper()
		list, err := s.RefusedAccounts(ctx)
		if err != nil {
			t.Fatalf("RefusedAccounts: %v", err)
		}
		return list
	}
	byUID := func(uid string) func(AllowedAccount) bool { return func(a AllowedAccount) bool { return a.UID == uid } }
	refusedUID := func(uid string) func(RefusedAccount) bool { return func(r RefusedAccount) bool { return r.UID == uid } }

	if i := slices.IndexFunc(allowed(), byUID(listed)); i < 0 || !allowed()[i].Syncs {
		t.Errorf("the listed account %s, syncing: %+v", listed, allowed())
	}
	if i := slices.IndexFunc(refusals(), refusedUID(refused)); i < 0 || refusals()[i].Reported {
		t.Fatalf("the refused account %s, not reported yet: %+v", refused, refusals())
	}
	if _, _, err := s.DroppedRefusals(ctx); err != nil {
		t.Errorf("DroppedRefusals: %v", err)
	}
	if err := s.MarkRefusalReported(ctx, refused); err != nil {
		t.Fatalf("MarkRefusalReported: %v", err)
	}
	if i := slices.IndexFunc(refusals(), refusedUID(refused)); i < 0 || !refusals()[i].Reported {
		t.Errorf("reported: %+v", refusals())
	}
	if err := s.RejectAccount(ctx, refused, "tests/collation.sh"); err != nil {
		t.Fatalf("RejectAccount: %v", err)
	}
	if i := slices.IndexFunc(refusals(), refusedUID(refused)); i < 0 || !refusals()[i].Rejected {
		t.Errorf("rejected: %+v", refusals())
	}
	if err := s.AllowAccount(ctx, refused, "approved", "tests/collation.sh"); err != nil {
		t.Fatalf("AllowAccount: %v", err)
	}
	if i := slices.IndexFunc(allowed(), byUID(refused)); i < 0 || allowed()[i].Syncs {
		t.Errorf("allowed, not syncing yet: %+v", allowed())
	}
	if slices.IndexFunc(refusals(), refusedUID(refused)) >= 0 {
		t.Errorf("allowed, still refused: %+v", refusals())
	}
	if err := s.RemoveAllowedAccount(ctx, refused); err != nil {
		t.Fatalf("RemoveAllowedAccount: %v", err)
	}
	if slices.IndexFunc(allowed(), byUID(refused)) >= 0 {
		t.Errorf("removed, still allowed: %+v", allowed())
	}

	if err := s.ResyncNodeLoad(ctx, node); err != nil {
		t.Fatalf("ResyncNodeLoad(%q): %v", node, err)
	}
	if counted, accounts, found, err := s.NodeLoad(ctx, node); err != nil || !found || counted != accounts {
		t.Errorf("NodeLoad(%q): %d counted, %d accounts, found %v, %v", node, counted, accounts, found, err)
	}
	if _, err := s.Status(ctx); err != nil {
		t.Errorf("Status: %v", err)
	}
	if users, err := s.Users(ctx); err != nil || slices.IndexFunc(users, func(u SyncUser) bool { return u.UID == listed }) < 0 {
		t.Errorf("Users: %+v, %v", users, err)
	}
}
