package main

import (
	"context"
	"database/sql/driver"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/go-sql-driver/mysql"
	"github.com/jackc/pgx/v5/pgconn"
)

var (
	lineVerified = tokenVerified + ":1|ms|#token_type:OAuth\n"
	lineIssued   = tokenIssued + ":0|ms\n"
	lineGet      = "syncstorage.request.get_collections:1|c|#tokenserver_origin:rust\n"
	lineTs       = "syncstorage.tokenserver.storage.get_users:0|ms\n"
)

// tokenTest: a recorder on a clock of its own, what it writes in a tally
type tokenTest struct {
	r     *Recorder
	now   time.Time
	tally *errorTally
}

func newTokenTest() *tokenTest {
	tt := &tokenTest{now: time.Unix(1_800_000_000/60*60, 0), tally: newErrorTally()}
	tt.r = &Recorder{current: map[string]*metric{}, cumulative: map[string]*metric{}}
	tt.r.clock = func() time.Time { return tt.now }
	return tt
}

// send: a datagram of a sender d after the last one, written right away (a flush);
// the tokens refused then
func (tt *tokenTest) send(d time.Duration, sender, packet string) int64 {
	tt.now = tt.now.Add(d)
	tt.r.receive(sender, packet)
	minute, current, past := tt.r.drain()
	for name, m := range current {
		tt.tally.add(minute, name, m.count)
	}
	for k, m := range past {
		tt.tally.add(k.minute, k.name, m.count)
	}
	n, _, _ := tt.tally.refused()
	return n
}

func (tt *tokenTest) minute() int64 { return tt.now.Unix() / 60 * 60000 }

// TestTokensRefusedOfSplitDatagrams: the captured datagrams, each a minute after the
// one before, from the two buffers of syncstorage-rs. The verifications at the end of
// a datagram get their token in the next one: the four refused, never more on the way
func TestTokensRefusedOfSplitDatagrams(t *testing.T) {
	packets := capturedPackets(t)
	// what each datagram verified and did not issue, as if refused there
	perDatagram := int64(0)
	for _, p := range packets {
		r := &Recorder{current: map[string]*metric{}, cumulative: map[string]*metric{}}
		r.parseStatsd(p)
		if v := r.current[tokenVerified]; v != nil {
			n := v.count
			if c := r.current[tokenIssued]; c != nil {
				n -= c.count
			}
			perDatagram += max(n, 0)
		}
	}
	if perDatagram <= 4 {
		t.Errorf("%d verified and not issued per datagram: no split to test", perDatagram)
	}
	tt := newTokenTest()
	var after []int64
	for _, p := range packets {
		sender := "sync:1"
		if !strings.Contains(strings.ReplaceAll(p, "syncstorage.tokenserver.", ""), "syncstorage.") {
			sender = "sync:2"
		}
		n := tt.send(time.Minute, sender, p)
		if n > 4 || (len(after) > 0 && n < after[len(after)-1]) {
			t.Errorf("after each datagram: %v %d", after, n)
		}
		after = append(after, n)
	}
	if n, _, per := tt.tally.refused(); n != 4 {
		t.Errorf("%d refused: %v", n, per)
	}
	// the same minutes without the recorder's count (an admin UI from before it): the
	// guess of verified minus issued, once something newer came in
	legacy := newErrorTally()
	for m, n := range tt.tally.verified {
		legacy.add(m, tokenVerified, n)
	}
	for m, n := range tt.tally.issued {
		legacy.add(m, tokenIssued, n)
	}
	legacy.add(tt.minute()+60000, "syncstorage.request.get_collections", 1)
	if n, _, per := legacy.refused(); n != 4 {
		t.Errorf("before the recorder's count: %d refused: %v", n, per)
	}
}

// TestTokensRefusedNoneRefused: sign-ins only, every one with its token, the datagrams
// cut between a verification and its token. The guess of the minutes alone counted one
// refused, then none again (test_errors_by_kind saw no new one): the recorder none
func TestTokensRefusedNoneRefused(t *testing.T) {
	v, c := lineVerified, lineIssued
	tt := newTokenTest()
	for i, p := range []string{
		v + c + v + c + v,     // its last token in the next one
		c + v + c + v,         // the token of the one before, ends on a verification
		c + v + c + v + c + v, // and so on
		c + v + c + c,
		lineGet, // a minute later
	} {
		d := 2 * time.Second
		if i == 4 {
			d = time.Minute
		}
		tt.send(0, "sync:2", lineTs) // the tokenserver's buffer, another socket
		if n := tt.send(d, "sync:1", p); n != 0 {
			t.Errorf("after datagram %d: %d refused", i+1, n)
		}
	}
	// what the minutes alone said after the second one
	legacy := newErrorTally()
	legacy.add(60000, tokenVerified, 3)
	legacy.add(60000, tokenIssued, 2)
	legacy.add(120000, tokenVerified, 2)
	legacy.add(120000, tokenIssued, 2)
	legacy.add(180000, "syncstorage.tokenserver.storage.get_users", 2)
	if n, _, _ := legacy.refused(); n != 1 {
		t.Errorf("the minutes alone: %d refused", n)
	}
}

// TestTokensRefusedSlowToken: a token that comes after several datagrams of other
// requests (a wait for a database connection), within tokenWait: not refused
func TestTokensRefusedSlowToken(t *testing.T) {
	tt := newTokenTest()
	tt.send(0, "sync:1", lineVerified)
	for i := 0; i < 5; i++ {
		if n := tt.send(6*time.Second, "sync:1", strings.Repeat(lineGet, 8)); n != 0 {
			t.Fatalf("datagram %d before the token: %d refused", i+1, n)
		}
	}
	tt.send(5*time.Second, "sync:1", lineIssued+lineGet)
	if n := tt.send(time.Minute, "sync:1", lineGet); n != 0 {
		t.Errorf("%d refused", n)
	}
}

// TestTokensRefusedBusy: one refused among sign-ins every 2 s: counted once, in the
// minute of its verification, while the sign-ins go on. Paired with the oldest it would
// never be counted: each token would pay off the verification before its own
func TestTokensRefusedBusy(t *testing.T) {
	tt := newTokenTest()
	var minute int64
	for i := 0; i < 90; i++ {
		p := lineVerified + lineGet + lineIssued
		if i == 5 {
			p = lineVerified + lineGet
		}
		tt.send(2*time.Second, "sync:1", p)
		if i == 5 {
			minute = tt.minute()
		}
	}
	n, last, per := tt.tally.refused()
	if n != 1 || per[minute] != 1 || !last.Equal(time.UnixMilli(minute)) {
		t.Errorf("%d refused %v, its verification in %d", n, per, minute)
	}
}

// TestTokensRefusedSlowAndRefused: a slow token and refused ones next to it: as many
// refused as verifications without a token
func TestTokensRefusedSlowAndRefused(t *testing.T) {
	for refused := 1; refused <= 2; refused++ {
		tt := newTokenTest()
		tt.send(0, "sync:1", lineVerified) // its token comes late
		for i := 0; i < refused; i++ {
			tt.send(time.Second, "sync:1", lineVerified+lineGet)
		}
		for i := 0; i < 4; i++ {
			tt.send(5*time.Second, "sync:1", strings.Repeat(lineGet, 8))
		}
		tt.send(5*time.Second, "sync:1", lineIssued)
		if n := tt.send(time.Minute, "sync:1", lineGet); n != int64(refused) {
			t.Errorf("%d refused and a slow token: %d refused", refused, n)
		}
	}
}

// TestTokensRefusedSenders: each sender on its own: the tokenserver's buffer (another
// socket) does not settle the Sync server's, a second Sync server's token does not pay
// off the first one's verification. Refused in the minute its verification was
// written in, an earlier one
func TestTokensRefusedSenders(t *testing.T) {
	tt := newTokenTest()
	tt.send(0, "sync:1", lineVerified+lineGet)
	minute := tt.minute()
	tt.send(time.Second, "other:1", lineIssued)
	for i := 0; i < 5; i++ {
		if n := tt.send(20*time.Second, "sync:2", lineTs); n != 0 {
			t.Fatalf("only the tokenserver's datagrams: %d refused", n)
		}
	}
	if n := tt.send(time.Second, "sync:1", lineGet); n != 1 {
		t.Errorf("%d refused", n)
	}
	if _, _, per := tt.tally.refused(); per[minute] != 1 || minute == tt.minute() {
		t.Errorf("%v, its verification in %d", per, minute)
	}
}

// TestTokensRefusedBounds: what a sender leaves open, and the senders followed, are
// bounded; a quiet sender is dropped (what it had open not counted); a line of the
// recorder's name from a sender is not taken, nor in the statsd totals
func TestTokensRefusedBounds(t *testing.T) {
	tt := newTokenTest()
	if n := tt.send(0, "sync:1", strings.Repeat(lineVerified, maxOpenTokens+3)); n != 3 {
		t.Errorf("over the bound: %d refused", n)
	}
	if got := len(tt.r.tokens["sync:1"].open); got != maxOpenTokens {
		t.Errorf("%d open", got)
	}
	for i := 0; i < maxTokenSenders+4; i++ {
		tt.send(time.Second, fmt.Sprintf("sync:%d", 100+i), lineVerified)
	}
	if len(tt.r.tokens) != maxTokenSenders {
		t.Errorf("%d senders", len(tt.r.tokens))
	}
	tt.now = tt.now.Add(tokenSenderIdle)
	if n := tt.send(0, "sync:1", tokensRefusedMetric+":5|c\n"+lineGet); n != 3 || len(tt.r.tokens) != 1 {
		t.Errorf("after the quiet ones: %d refused, %d senders", n, len(tt.r.tokens))
	}
	if _, ok := tt.r.cumulative[tokensRefusedMetric]; ok {
		t.Error("in the statsd totals")
	}
}

// TestTokensRefusedTraffic: counted with the errors of the minute, the verification
// already in its requests
func TestTokensRefusedTraffic(t *testing.T) {
	tt := newTokenTest()
	tt.send(0, "sync:1", lineVerified+lineGet)
	tt.send(time.Minute, "sync:1", lineGet)
	from := tt.minute() - 60000
	if tr := tt.tally.TrafficBetween(from, from+60000); tr.Errors != 1 || tr.Requests != 2 {
		t.Errorf("%+v", tr)
	}
}

// tokenTimer: the timer of a token request (syncstorage-rs 0.24 and later)
func tokenTimer(method, status string) string {
	return fmt.Sprintf("syncstorage.request.duration:3|ms|#route:/1.0/{application}/{version},method:%s,status:%s\n", method, status)
}

const lineHeartbeat = "syncstorage.request.duration:1|ms|#route:/__heartbeat__,method:GET,status:200\n"

// TestTokenRequestsOfSplitMinutes: a timed sender's verification in one minute, its token
// and timer in the next: one request, not one per minute (the review's 5 for 4). Also
// for a sender whose first timer comes after a verification, and next to a sender
// without timers (before 0.24, a rolling upgrade)
func TestTokenRequestsOfSplitMinutes(t *testing.T) {
	for _, first := range []string{lineHeartbeat, ""} {
		tt := newTokenTest()
		if first != "" {
			tt.send(time.Minute, "sync:1", first)
		}
		// request A verified in minute 1, a storage request
		tt.send(time.Minute, "sync:1", lineGet+lineVerified)
		// A's token and timer in minute 2; request B refused, a storage request
		tt.send(time.Minute, "sync:1", lineIssued+tokenTimer("GET", "200")+lineVerified+tokenTimer("GET", "401")+lineGet)
		if tr := tt.tally.Traffic(); tr.Requests != 4 || tr.Errors != 1 {
			t.Errorf("first %q: %+v, want 4 requests (2 token requests, 2 storage), 1 error", first, tr)
		}
		if n := tt.r.TokensRefused(); n != 1 {
			t.Errorf("first %q: Prometheus counter %d", first, n)
		}
	}
	// a sender without timers next to it: its token requests by their verifications
	tt := newTokenTest()
	tt.send(time.Minute, "sync:1", lineHeartbeat)
	tt.send(time.Second, "sync:1", lineVerified+lineIssued+tokenTimer("GET", "200"))
	tt.send(time.Second, "old:1", lineVerified+lineIssued+lineVerified+lineIssued+lineGet)
	if tr := tt.tally.Traffic(); tr.Requests != 4 || tr.Errors != 0 {
		t.Errorf("mixed versions: %+v, want 4 requests", tr)
	}
}

// TestTokenTimersCounted: only Firefox's GETs are token requests (not a probe's POST,
// 405, nor another application, 404); refused from 400 to 599 only; an old Firefox for
// iOS refused by its user agent on a storage request counted once, as error.rejectua,
// next to a token request's 503
func TestTokenTimersCounted(t *testing.T) {
	tt := newTokenTest()
	tt.send(time.Minute, "sync:1", tokenTimer("POST", "405")+tokenTimer("HEAD", "200")+tokenTimer("GET", "404")+tokenTimer("GET", "405"))
	if tr := tt.tally.Traffic(); tr.Requests != 0 || tr.Errors != 0 {
		t.Errorf("probes: %+v", tr)
	}
	tt.send(time.Second, "sync:1", tokenTimer("GET", "600")+tokenTimer("GET", "abc")+tokenTimer("GET", "399"))
	if tr := tt.tally.Traffic(); tr.Requests != 3 || tr.Errors != 0 {
		t.Errorf("statuses out of 400-599: %+v", tr)
	}
	for name := range tt.r.current {
		if strings.HasPrefix(name, tokensRefusedStatusMetric) {
			t.Errorf("status name %s", name)
		}
	}
	tt.send(time.Second, "sync:1", "syncstorage.error.rejectua:1|c\n"+lineStorage503+tokenTimer("GET", "503"))
	if tr := tt.tally.Traffic(); tr.Requests != 5 || tr.Errors != 2 {
		t.Errorf("rejectua: %+v, want 5 requests (one more refused, one rejected by its user agent), 2 errors", tr)
	}
	if n := tt.r.TokensRefused(); n != 1 {
		t.Errorf("Prometheus counter %d", n)
	}
	app := testApp()
	app.rec = tt.r
	if out := prometheusText(t, app); !strings.Contains(out, "\n# TYPE ffs_sync_tokens_refused_total counter\nffs_sync_tokens_refused_total 1\n") {
		t.Errorf("Prometheus: %s", out)
	}
}

const (
	lineGauge      = "syncstorage.gauge:3|g\n"
	lineStorage503 = "syncstorage.request.duration:2|ms|#route:/1.5/{uid}/storage/{collection},method:POST,status:503\n"
)

// TestRejectUAOfStorage: syncstorage-rs refuses an old Firefox for iOS by its Sync user
// agent (Firefox-iOS-Sync/<20), which it sends on its storage requests only, its token
// client sending Firefox-iOS-FxA: a token 200, then each storage request an error.rejectua
// and a storage 503. Each counted once, as the error; a token 503 after them is a token
// refused (the review's sequence: 7 requests, 4 errors, 1 refused)
func TestRejectUAOfStorage(t *testing.T) {
	tt := newTokenTest()
	for range 3 {
		tt.send(time.Second, "sync:1", tokenTimer("GET", "200")+"syncstorage.error.rejectua:1|c\n"+lineStorage503)
	}
	tt.send(time.Second, "sync:1", tokenTimer("GET", "503"))
	tt.send(time.Second, "sync:1", lineHeartbeat)
	if tr, n := tt.tally.Traffic(), tt.r.TokensRefused(); tr.Requests != 7 || tr.Errors != 4 || n != 1 {
		t.Errorf("%+v, %d refused: want 7 requests, 4 errors, 1 refused", tr, n)
	}
}

// TestNewStreamWaitsForATimer: a new stream (the admin UI restarted) refuses no open
// verification before tokenTimedWait: a Sync server timing its requests sends its first
// timer by then. One without timers is paired after it, in the minute of the verification
func TestNewStreamWaitsForATimer(t *testing.T) {
	tt := newTokenTest()
	tt.r.timedWait = tokenTimedWait
	tt.send(time.Minute, "sync:1", lineGauge+lineVerified)
	tt.send(25*time.Second, "sync:1", lineGauge)
	tt.send(25*time.Second, "sync:1", lineGauge)
	tt.send(10*time.Second, "sync:1", lineIssued+tokenTimer("GET", "200"))
	if tr, n := tt.tally.Traffic(), tt.r.TokensRefused(); tr.Requests != 1 || tr.Errors != 0 || n != 0 {
		t.Errorf("timed late: %+v, %d refused", tr, n)
	}
	tt = newTokenTest()
	tt.r.timedWait = tokenTimedWait
	tt.send(time.Minute, "old:1", lineGauge+lineVerified)
	at := tt.minute()
	tt.send(50*time.Second, "old:1", lineGauge)
	if n := tt.r.TokensRefused(); n != 0 {
		t.Errorf("before 0.24, refused before tokenTimedWait: %d", n)
	}
	tt.send(90*time.Second, "old:1", lineGauge)
	tt.send(time.Minute, "old:1", lineGauge)
	if _, _, per := tt.tally.refused(); tt.r.TokensRefused() != 1 || per[at] != 1 {
		t.Errorf("before 0.24, after tokenTimedWait: %d refused, %v (verified in %d)", tt.r.TokensRefused(), per, at)
	}
}

// TestFirstTimerClearsOpen: the open verifications of a sender are cleared at its first
// timer, before their tokens: not refused tokenWait later. A request refused with no token
// counts once, by its timer
func TestFirstTimerClearsOpen(t *testing.T) {
	tt := newTokenTest()
	tt.send(time.Minute, "sync:1", lineVerified+lineVerified)
	tt.send(time.Second, "sync:1", lineHeartbeat)
	tt.send(time.Second, "sync:1", lineIssued+tokenTimer("GET", "200")+tokenTimer("GET", "401"))
	tt.send(tokenWait+time.Second, "sync:1", lineGauge)
	tt.send(time.Minute, "sync:1", lineGauge)
	if tr, n := tt.tally.Traffic(), tt.r.TokensRefused(); tr.Requests != 2 || tr.Errors != 1 || n != 1 {
		t.Errorf("%+v, %d refused: want 2 requests, the 401 refused once", tr, n)
	}
}

// TestFlushAllOrNone: a flush the database fails writes nothing (a rollback) and goes
// back to the next one, which writes each row once: never a take-back without its count
func TestFlushAllOrNone(t *testing.T) {
	f := &fakeFxa{}
	fail := true
	f.execErr = func(query string, args []driver.Value) error {
		if fail && strings.Contains(query, "ffs_metrics") && len(args) > 1 && args[1] == tokenRequestsMetric {
			return errors.New("lost connection")
		}
		return nil
	}
	r := fakeRecorder(f)
	now := time.Unix(1_800_000_000/60*60, 0)
	r.clock = func() time.Time { return now }
	r.receive("sync:1", lineGet+lineVerified)
	r.addPast(now.Add(-time.Minute).UnixMilli()/60000*60000, tokenRequestsMetric, -1)
	r.flush()
	if st := f.statements(); len(st) == 0 || st[len(st)-1] != "ROLLBACK" {
		t.Fatalf("not rolled back: %v", st)
	}
	if len(r.pastAt) != 5 {
		t.Errorf("kept for the next flush: %v", r.pastAt)
	}
	fail = false
	before := len(f.statements())
	r.flush()
	st := f.statements()
	if st[len(st)-1] != "COMMIT" {
		t.Fatalf("not committed: %v", st[before:])
	}
	written := map[string]int64{}
	f.mu.Lock()
	for i := before; i < len(f.execs); i++ {
		if a := f.args[i]; len(a) == 4 {
			written[fmt.Sprintf("%v %v", a[0], a[1])] += a[2].(int64)
		}
	}
	f.mu.Unlock()
	minute, past := now.UnixMilli()/60000*60000, now.Add(-time.Minute).UnixMilli()/60000*60000
	want := map[string]int64{
		fmt.Sprintf("%d %s", minute, tokenRequestsMetric): 1, fmt.Sprintf("%d %s", past, tokenRequestsMetric): -1,
		fmt.Sprintf("%d %s", minute, tokenVerified): 1, fmt.Sprintf("%d syncstorage.request.get_collections", minute): 1,
		fmt.Sprintf("%d %s", minute, tokensRefusedMetric): 0,
	}
	if fmt.Sprint(written) != fmt.Sprint(want) {
		t.Errorf("written %v, want %v", written, want)
	}
	if r.pastAt != nil {
		t.Errorf("left: %v", r.pastAt)
	}
}

// TestStatsdNotFinite: NaN, ±Inf and values over maxValue are no metric (a row the
// database could refuse, sums that overflow): a counter's too after its sample rate
func TestStatsdNotFinite(t *testing.T) {
	r := &Recorder{current: map[string]*metric{}, cumulative: map[string]*metric{}}
	r.receive("sync:1", "syncstorage.x:NaN|ms\nsyncstorage.y:Inf|ms\nsyncstorage.z:-Inf|c\nsyncstorage.w:2|ms\n"+
		"syncstorage.big:1e308|ms\nsyncstorage.big:1e308|ms\nsyncstorage.huge:1e300|c\nsyncstorage.rated:1|c|@1e-300\n")
	for _, n := range []string{"syncstorage.x", "syncstorage.y", "syncstorage.z", "syncstorage.big", "syncstorage.huge", "syncstorage.rated"} {
		if r.current[n] != nil || r.cumulative[n] != nil {
			t.Errorf("%s kept", n)
		}
	}
	if m := r.current["syncstorage.w"]; m == nil || m.total != 2 {
		t.Errorf("the finite one: %+v", m)
	}
}

// TestFlushDropsABadRow: a row the database always refuses fails the transaction, is kept
// once, then written row by row: the others written, it dropped, the next flush in a
// transaction again
func TestFlushDropsABadRow(t *testing.T) {
	f := &fakeFxa{}
	f.execErr = func(query string, args []driver.Value) error {
		if strings.Contains(query, "ffs_metrics") && len(args) > 1 && args[1] == "syncstorage.bad" {
			return &mysql.MySQLError{Number: 1264, Message: "Out of range value for column 'count'"}
		}
		return nil
	}
	r := fakeRecorder(f)
	now := time.Unix(1_800_000_000/60*60, 0)
	r.clock = func() time.Time { return now }
	r.receive("sync:1", "syncstorage.bad:1|c\n"+lineGet)
	r.flush()
	if len(r.pastAt) != 4 || !r.flushFailed {
		t.Fatalf("kept after the first failure: %v", r.pastAt)
	}
	before := len(f.statements())
	now = now.Add(time.Minute)
	r.flush()
	if r.pastAt != nil || r.flushFailed {
		t.Errorf("left after row by row: %v %v", r.pastAt, r.flushFailed)
	}
	// after the transaction rolled back: row by row
	f.mu.Lock()
	for i := before; i < len(f.execs); i++ {
		if f.execs[i] == "ROLLBACK" {
			before = i + 1
		}
	}
	written := 0
	for i := before; i < len(f.execs); i++ {
		if a := f.args[i]; len(a) == 4 && a[1] != "syncstorage.bad" {
			written++
		}
	}
	f.mu.Unlock()
	if written != 3 {
		t.Errorf("%d rows written by the second flush, want 3 (the good ones)", written)
	}
	before = len(f.statements())
	r.receive("sync:1", lineGet)
	r.flush()
	if st := f.statements()[before:]; len(st) == 0 || st[0] != "BEGIN" || st[len(st)-1] != "COMMIT" {
		t.Errorf("next flush: %v", st)
	}
}

// TestFlushInChunks: a big batch (kept through an outage) is written by transactions of
// flushChunk rows, each its own; a chunk that fails keeps itself and the ones after it
func TestFlushInChunks(t *testing.T) {
	f := &fakeFxa{}
	execs := 0
	f.execErr = func(query string, args []driver.Value) error {
		if strings.Contains(query, "ffs_metrics") {
			execs++
			if execs == flushChunk+10 {
				return errors.New("lost connection")
			}
		}
		return nil
	}
	r := fakeRecorder(f)
	r.clock = func() time.Time { return time.Unix(1_800_000_000/60*60, 0) }
	n := 2*flushChunk + 5
	for i := range n {
		r.addPast(int64(i)*60000, tokenRequestsMetric, 1)
	}
	r.flush()
	commits := 0
	for _, st := range f.statements() {
		if st == "COMMIT" {
			commits++
		}
	}
	if commits != 1 || len(r.pastAt) != n-flushChunk {
		t.Errorf("%d commits, %d rows kept: want 1, %d", commits, len(r.pastAt), n-flushChunk)
	}
	r.flush()
	if r.pastAt != nil {
		t.Errorf("left: %d", len(r.pastAt))
	}
}

// inTx: the fake's last statement is in a transaction (a BEGIN not ended yet)
func inTx(f *fakeFxa) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	for i := len(f.execs) - 2; i >= 0; i-- {
		switch f.execs[i] {
		case "BEGIN":
			return true
		case "COMMIT", "ROLLBACK":
			return false
		}
	}
	return false
}

// metricExecs: the upserts of ffs_metrics from statement from on, those after the last
// ROLLBACK (row by row) if after is set: their "minute name" and count
func metricExecs(f *fakeFxa, from int, after bool) map[string]int64 {
	f.mu.Lock()
	defer f.mu.Unlock()
	if after {
		for i := from; i < len(f.execs); i++ {
			if f.execs[i] == "ROLLBACK" {
				from = i + 1
			}
		}
	}
	got := map[string]int64{}
	for i := from; i < len(f.execs); i++ {
		if a := f.args[i]; len(a) == 4 && strings.Contains(f.execs[i], "ffs_metrics") {
			got[fmt.Sprintf("%v %v", a[0], a[1])] += a[2].(int64)
		}
	}
	return got
}

func flushTestRecorder(f *fakeFxa) *Recorder {
	r := fakeRecorder(f)
	now := time.Unix(1_800_000_000/60*60, 0)
	r.clock = func() time.Time { return now }
	return r
}

// TestFlushOutageKeepsAll: the database down for two flushes (every statement fails): no
// row dropped, all kept; written once each when it is back
func TestFlushOutageKeepsAll(t *testing.T) {
	f := &fakeFxa{}
	down := true
	f.execErr = func(query string, _ []driver.Value) error {
		if down && strings.Contains(query, "ffs_metrics") {
			return driver.ErrBadConn
		}
		return nil
	}
	r := flushTestRecorder(f)
	r.receive("sync:1", lineGet+lineVerified)
	r.flush()
	r.flush()
	if len(r.pastAt) != 4 || !r.flushFailed {
		t.Fatalf("after two failed flushes: %v %v", r.pastAt, r.flushFailed)
	}
	down = false
	before := len(f.statements())
	r.flush()
	if got := metricExecs(f, before, false); len(got) != 4 || r.pastAt != nil || r.flushFailed {
		t.Errorf("back: %v, left %v", got, r.pastAt)
	}
}

// TestFlushOutageMidPass: the database lost during the row-by-row pass: the row written
// stays written, the one that failed and the rest are kept, none dropped
func TestFlushOutageMidPass(t *testing.T) {
	f := &fakeFxa{}
	singles := 0
	f.execErr = func(query string, _ []driver.Value) error {
		if !strings.Contains(query, "ffs_metrics") {
			return nil
		}
		if inTx(f) {
			return driver.ErrBadConn
		}
		if singles++; singles > 1 {
			return errors.New("connection refused")
		}
		return nil
	}
	r := flushTestRecorder(f)
	r.receive("sync:1", lineGet+lineVerified)
	r.flush()
	before := len(f.statements())
	r.flush()
	if got := metricExecs(f, before, true); len(got) != 2 {
		t.Errorf("tried row by row: %v, want 2 (one written, one failed)", got)
	}
	if len(r.pastAt) != 3 || !r.flushFailed {
		t.Errorf("kept: %v %v, want the 3 not written", r.pastAt, r.flushFailed)
	}
}

// TestFlushFailedReset: a failure after a flush that worked is a plain requeue, no row by
// row: flushFailed was reset
func TestFlushFailedReset(t *testing.T) {
	f := &fakeFxa{}
	down := true
	f.execErr = func(query string, _ []driver.Value) error {
		if down && strings.Contains(query, "ffs_metrics") {
			return driver.ErrBadConn
		}
		return nil
	}
	r := flushTestRecorder(f)
	r.receive("sync:1", lineGet)
	r.flush()
	down = false
	r.flush()
	if r.flushFailed {
		t.Fatal("flushFailed after a flush that worked")
	}
	down = true
	r.receive("sync:1", lineGet)
	before := len(f.statements())
	r.flush()
	if got := metricExecs(f, before, true); len(got) != 0 {
		t.Errorf("row by row after one failure: %v", got)
	}
	if len(r.pastAt) != 3 {
		t.Errorf("kept: %v", r.pastAt)
	}
}

// TestFlushPassDeadline: the row-by-row pass stops at flushEachTime (a slow database), the
// rows not tried kept, none dropped; a flush within a short time (the shutdown) returns
func TestFlushPassDeadline(t *testing.T) {
	defer func(d time.Duration) { flushEachTime = d }(flushEachTime)
	flushEachTime = 400 * time.Millisecond
	f := &fakeFxa{}
	f.execErr = func(query string, _ []driver.Value) error {
		if !strings.Contains(query, "ffs_metrics") {
			return nil
		}
		if inTx(f) {
			return driver.ErrBadConn
		}
		time.Sleep(25 * time.Millisecond)
		return nil
	}
	r := flushTestRecorder(f)
	const n = 80 // 2 s of rows at 25 ms: more than the pass's 400 ms, on a slow runner too
	for i := range n {
		r.addPast(int64(i+1)*60000, tokenRequestsMetric, 1)
	}
	r.flush()
	before := len(f.statements())
	start := time.Now()
	r.flush()
	got := metricExecs(f, before, true)
	written := len(got)
	// the oldest minutes first (sortedKeys): a pass cut short writes those, the newest wait
	for i := 1; i <= written; i++ {
		if _, ok := got[fmt.Sprintf("%d %s", int64(i)*60000, tokenRequestsMetric)]; !ok {
			t.Errorf("minute %d not among the %d written first: %v", i, written, slices.Sorted(func(yield func(string) bool) {
				for k := range got {
					if !yield(k) {
						return
					}
				}
			}))
			break
		}
	}
	if took := time.Since(start); took > 1500*time.Millisecond {
		t.Errorf("the pass took %v", took)
	}
	if written == 0 || written >= n || written+len(r.pastAt) != n || !r.flushFailed {
		t.Errorf("%d written, %d kept: want some written, the rest kept", written, len(r.pastAt))
	}
	// the shutdown's flush: bounded by its own time, under the pass's, the rest kept
	flushEachTime = 10 * time.Second
	r = flushTestRecorder(f)
	for i := range 200 { // 5 s of rows
		r.addPast(int64(i+1)*60000, tokenRequestsMetric, 1)
	}
	r.flushFailed = true
	start = time.Now()
	r.flushWithin(100 * time.Millisecond)
	if took := time.Since(start); took > 2500*time.Millisecond || len(r.pastAt) == 0 {
		t.Errorf("the shutdown's flush took %v, %d kept", took, len(r.pastAt))
	}
}

// TestDataError: only the database's refusals of a row's data are dropped
func TestDataError(t *testing.T) {
	for err, want := range map[error]bool{
		&mysql.MySQLError{Number: 1264}:                           true,
		&mysql.MySQLError{Number: 1690}:                           true, // count + VALUES(count) over BIGINT
		&mysql.MySQLError{Number: 1048}:                           true,
		&mysql.MySQLError{Number: 1265}:                           true,
		&mysql.MySQLError{Number: 1292}:                           true,
		&mysql.MySQLError{Number: 1367}:                           true,
		&mysql.MySQLError{Number: 1366}:                           true,
		fmt.Errorf("upsert: %w", &mysql.MySQLError{Number: 1406}): true,
		&mysql.MySQLError{Number: 1213}:                           false, // a deadlock
		&mysql.MySQLError{Number: 2013}:                           false, // connection lost
		&pgconn.PgError{Code: "22003"}:                            true,  // numeric value out of range
		&pgconn.PgError{Code: "22001"}:                            true,  // string data right truncation
		&pgconn.PgError{Code: "08006"}:                            false, // connection failure
		&pgconn.PgError{Code: "40P01"}:                            false, // a deadlock
		driver.ErrBadConn:                                         false,
		errors.New("i/o timeout"):                                 false,
	} {
		if got := dataError(err); got != want {
			t.Errorf("%v: %v", err, got)
		}
	}
}

// TestStopWaitsForTheLastFlush: at a stop the recorder's last flush ends before stop
// returns (and so serve, and the process): the last minute of counts is written
func TestStopWaitsForTheLastFlush(t *testing.T) {
	f := &fakeFxa{}
	f.execErr = func(query string, _ []driver.Value) error {
		if strings.Contains(query, "ffs_metrics") {
			time.Sleep(200 * time.Millisecond)
		}
		return nil
	}
	r := fakeRecorder(f)
	r.receive("sync:1", lineGet)
	ctx, cancel := context.WithCancel(context.Background())
	done := r.start(ctx)
	cancel()
	shutdown, cancelShutdown := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancelShutdown()
	stop(shutdown, []*http.Server{{}}, done)
	if st := f.statements(); len(st) == 0 || st[len(st)-1] != "COMMIT" {
		t.Errorf("stop returned before the last flush ended: %v", st)
	}
	// a flush that does not end: stop returns at the end of its time
	start := time.Now()
	short, cancelShort := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancelShort()
	stop(short, nil, make(chan struct{}))
	if took := time.Since(start); took > time.Second {
		t.Errorf("stop waited %v", took)
	}
}
