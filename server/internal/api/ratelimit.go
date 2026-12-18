package api

import (
	"net"
	"net/http"
	"net/netip"
	"sync"
	"time"
)

// maxTrackedClients bounds the rate limiter's memory. When it is full and no client's window has ended, new clients
// are refused (fail closed).
const maxTrackedClients = 4096

// rateLimiter allows each client `limit` failures in a fixed window that starts at its first failure. Requests that
// do not fail never use the budget, so many good clients behind one proxy address share it safely.
type rateLimiter struct {
	mu         sync.Mutex
	limit      int
	window     time.Duration
	maxClients int
	clients    map[string]rateWindow
	lastSweep  time.Time
	sweeps     int // for tests
}

type rateWindow struct {
	start    time.Time
	failures int
}

func newRateLimiter(limit int, window time.Duration, maxClients int) *rateLimiter {
	return &rateLimiter{limit: limit, window: window, maxClients: maxClients, clients: map[string]rateWindow{}}
}

// allow reports whether a request from client may go on: it has failures to spare in its window, or it is not
// tracked and there is room to track it.
func (l *rateLimiter) allow(client string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.maybeSweep(now)
	w, ok := l.clients[client]
	if ok {
		return now.Sub(w.start) >= l.window || w.failures < l.limit
	}
	return len(l.clients) < l.maxClients
}

// fail counts one failed request from client. When the limiter is full, an untracked client is not added.
func (l *rateLimiter) fail(client string, now time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.maybeSweep(now)
	w, ok := l.clients[client]
	switch {
	case ok && now.Sub(w.start) < l.window:
		w.failures++
		l.clients[client] = w
	case ok || len(l.clients) < l.maxClients:
		l.clients[client] = rateWindow{start: now, failures: 1}
	}
}

// maybeSweep forgets clients whose window ended, at most once per window.
func (l *rateLimiter) maybeSweep(now time.Time) {
	if l.lastSweep.IsZero() {
		l.lastSweep = now
		return
	}
	if now.Sub(l.lastSweep) < l.window {
		return
	}
	l.lastSweep = now
	l.sweeps++
	for k, w := range l.clients {
		if now.Sub(w.start) >= l.window {
			delete(l.clients, k)
		}
	}
}

// clientKey is the rate-limit key of a request: its IPv4 address, or the /64 of its IPv6 address (one network gets
// many IPv6 addresses).
func clientKey(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return host
	}
	addr = addr.WithZone("").Unmap()
	if addr.Is4() {
		return addr.String()
	}
	prefix, err := addr.Prefix(64)
	if err != nil {
		return addr.String()
	}
	return prefix.String()
}
