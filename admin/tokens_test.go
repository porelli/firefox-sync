package main

import (
	"database/sql/driver"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"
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
// 405, nor another application, 404); refused from 400 to 599 only; the 503 of an old
// Firefox for iOS refused by its user agent counted once, as error.rejectua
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
	tt.send(time.Second, "sync:1", "syncstorage.error.rejectua:1|c\n"+tokenTimer("GET", "503")+tokenTimer("GET", "503"))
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

// TestRejectUAOnlyItsTimer: the mark of an error.rejectua goes only to a 503 of the token
// route: not to another request's storage 503 nor a token request's 200 in between
func TestRejectUAOnlyItsTimer(t *testing.T) {
	tt := newTokenTest()
	tt.send(time.Minute, "sync:1", "syncstorage.error.rejectua:1|c\n"+lineStorage503+tokenTimer("GET", "200")+tokenTimer("GET", "503"))
	// the rejected request (its error), the 200: no token refused
	if tr, n := tt.tally.Traffic(), tt.r.TokensRefused(); tr.Requests != 2 || tr.Errors != 1 || n != 0 {
		t.Errorf("%+v, %d refused: want 2 requests, 1 error, none refused", tr, n)
	}
	// the mark taken: the next token 503 is a token refused
	tt.send(time.Second, "sync:1", tokenTimer("GET", "503"))
	if tr, n := tt.tally.Traffic(), tt.r.TokensRefused(); tr.Requests != 3 || tr.Errors != 2 || n != 1 {
		t.Errorf("after: %+v, %d refused", tr, n)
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
