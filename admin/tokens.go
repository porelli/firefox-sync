package main

import (
	"strconv"
	"time"
)

// The tokens refused, from the token requests verified (syncstorage.token_verification)
// and the tokens issued (syncstorage.token_creation) in the order the Sync server sent
// them. syncstorage-rs sends the verification at the end of the request's extractor and
// the token at the end of its handler: in between it reads and updates the user in the
// tokenserver database, waiting for a connection at most
// SYNC_TOKENSERVER__DATABASE_POOL_CONNECTION_TIMEOUT (30 s by default). It sends its
// metrics when 512 bytes are buffered, other requests' lines between the two. So a
// token, when there is one, is buffered at most tokenWait after its verification; a
// datagram of the same sender that comes later was sent after it was buffered and
// brought it, or one before it did. A verification still open then is refused.

const (
	// the pool's 30 s for a connection, and its queries
	tokenWait = 40 * time.Second
	// verifications still open per sender: over it the oldest is refused
	maxOpenTokens = 10000
	// senders followed at once (a Sync server sends from one port for these): over it the
	// one quiet the longest is dropped
	maxTokenSenders = 16
	// a sender quiet that long is dropped, its open verifications not counted (a Sync
	// server restarted sends from another port, what it had buffered is gone)
	tokenSenderIdle = 10 * time.Minute
	// how long a new stream is given to send a timer before its verifications are paired
	tokenTimedWait = 2 * time.Minute
)

// openToken: a verification without its token yet, when it came, and the minute the
// recorder wrote it in (0: not written yet)
type openToken struct {
	at     time.Time
	minute int64
}

// tokenStream: the open verifications of a sender, oldest first. One stream per sender
// address: syncstorage-rs sends the token timers from one socket, several Sync servers
// (or one restarted) do not mix
type tokenStream struct {
	open []openToken
	seen time.Time
	// when the stream started: its verifications are refused only from r.timedWait on
	// (tokenTimedWait), unless it times its requests by then
	since time.Time
	// the sender times its requests (syncstorage-rs 0.24, its first timer of any route):
	// its token requests are counted from their timers (tokenRequest), not paired
	timed bool
	// before: the token requests counted from its verifications, per minute written (0:
	// the minute being recorded), those of the last tokenSenderIdle. Taken back when it
	// turns out to time them (timedStream): their timers come after
	counted map[int64]int64
	// error.rejectua seen whose request's timer (a 503) has not come yet
	rejectUA int64
}

// tokenStream of a sender, with r.mu held
func (r *Recorder) tokenStream(sender string, now time.Time) *tokenStream {
	if r.tokens == nil {
		r.tokens = map[string]*tokenStream{}
	}
	s := r.tokens[sender]
	if s == nil {
		if len(r.tokens) >= maxTokenSenders {
			quiet := ""
			for k, o := range r.tokens {
				if quiet == "" || o.seen.Before(r.tokens[quiet].seen) {
					quiet = k
				}
			}
			delete(r.tokens, quiet)
		}
		s = &tokenStream{since: now}
		r.tokens[sender] = s
	}
	s.seen = now
	return s
}

// tokenLine follows a line of a datagram, with r.mu held: a token pays off the latest
// open verification. Not the oldest: under steady sign-ins a refused one would be paid
// off by the next request's token, that request's verification by the next one's, and
// the one left open would never be tokenWait old. The latest leaves a refused one open
// to age; a slow token that pays off a newer refused one instead leaves its own
// verification open: one refused all the same, in the minute of the other
func (r *Recorder) tokenLine(s *tokenStream, name string, now time.Time) {
	if s.timed {
		return
	}
	switch name {
	case tokenVerified:
		// a token request, until the sender turns out to time them
		r.currentMetric(tokenRequestsMetric).count++
		if s.counted == nil {
			s.counted = map[int64]int64{}
		}
		s.counted[0]++
		if len(s.open) >= maxOpenTokens {
			r.refuseToken(s.open[0])
			s.open = s.open[1:]
		}
		s.open = append(s.open, openToken{at: now})
	case tokenIssued:
		if len(s.open) > 0 {
			s.open = s.open[:len(s.open)-1]
		}
	}
}

// timedStream: the sender sent a timer (syncstorage.request.duration, syncstorage-rs 0.24),
// with r.mu held. From its first one its verifications are no longer paired nor counted:
// the open ones and those counted (s.counted) are of requests whose timers come after
// (the same buffer, in order), so their counts are taken back
func (r *Recorder) timedStream(s *tokenStream) {
	if s.timed {
		return
	}
	s.timed, s.open = true, nil
	for m, n := range s.counted {
		if m == 0 {
			r.currentMetric(tokenRequestsMetric).count -= n
		} else {
			r.addPast(m, tokenRequestsMetric, -n)
		}
	}
	s.counted = nil
}

// tokenRequest counts the timer of a token request (syncstorage.request.duration of
// tokenRoute, sent when the request ends, whatever the outcome), with r.mu held. Firefox
// asks for a token with a GET: not a request of Firefox, another method (405) or another
// application or version (404), probes of the URL. Refused with a status of 400 to 599:
// a request without a token too (refused before its verification)
func (r *Recorder) tokenRequest(method, status string) {
	code, err := strconv.Atoi(status)
	if method != "GET" || code == 404 || code == 405 {
		return
	}
	r.currentMetric(tokenRequestsMetric).count++
	if err == nil && code >= 400 && code <= 599 {
		r.countRefused(0)
		r.currentMetric(tokensRefusedStatusMetric+strconv.Itoa(code)).count++
	}
}

// countRefused counts a token refused in a minute written (0: the one being recorded),
// with r.mu held
func (r *Recorder) countRefused(minute int64) {
	r.tokensRefusedTotal++
	if minute == 0 {
		r.currentMetric(tokensRefusedMetric).count++
		return
	}
	r.addPast(minute, tokensRefusedMetric, 1)
}

// tokenDatagram ends a datagram of the sender, with r.mu held: the verifications open
// for tokenWait are refused
func (r *Recorder) tokenDatagram(s *tokenStream, now time.Time) {
	// a new stream (the admin UI or the Sync server restarted, a sender dropped and back):
	// not refused before it had the time to send a timer. A Sync server of 0.24 and later
	// sends one with every request and health check, within seconds; only before 0.24 its
	// open verifications wait that long, refused then in the minute of their verification
	if !s.timed && now.Sub(s.since) < r.timedWait {
		return
	}
	for len(s.open) > 0 && now.Sub(s.open[0].at) >= tokenWait {
		r.refuseToken(s.open[0])
		s.open = s.open[1:]
	}
}

// refuseToken counts a token refused in the minute its verification was written in,
// with r.mu held
func (r *Recorder) refuseToken(t openToken) {
	r.countRefused(t.minute)
}

// tokensWritten: the open verifications are in the minute being written, with r.mu
// held; the senders quiet for tokenSenderIdle dropped
func (r *Recorder) tokensWritten(minute int64, now time.Time) {
	for k, s := range r.tokens {
		if now.Sub(s.seen) >= tokenSenderIdle {
			delete(r.tokens, k)
			continue
		}
		for i := range s.open {
			if s.open[i].minute == 0 {
				s.open[i].minute = minute
			}
		}
		if n := s.counted[0]; n > 0 {
			delete(s.counted, 0)
			s.counted[minute] += n
		}
		for m := range s.counted {
			if m != 0 && m < minute-tokenSenderIdle.Milliseconds() {
				delete(s.counted, m)
			}
		}
	}
}

// currentMetric: the counter of the metric in the minute being recorded, with r.mu held
func (r *Recorder) currentMetric(name string) *metric {
	m := r.current[name]
	if m == nil {
		m = &metric{}
		r.current[name] = m
	}
	return m
}
