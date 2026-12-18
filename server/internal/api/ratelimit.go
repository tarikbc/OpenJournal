package api

import (
	"sync"
	"time"
)

// maxTrackedClients bounds the rate limiter's memory. Past it, clients whose window ended are forgotten.
const maxTrackedClients = 4096

// rateLimiter allows `limit` requests per client in each fixed window that starts at the client's first request.
type rateLimiter struct {
	mu      sync.Mutex
	limit   int
	window  time.Duration
	clients map[string]rateWindow
}

type rateWindow struct {
	start time.Time
	count int
}

func newRateLimiter(limit int, window time.Duration) *rateLimiter {
	return &rateLimiter{limit: limit, window: window, clients: map[string]rateWindow{}}
}

// allow counts one request from client and reports whether it is within the limit.
func (l *rateLimiter) allow(client string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.clients) >= maxTrackedClients {
		for k, w := range l.clients {
			if now.Sub(w.start) >= l.window {
				delete(l.clients, k)
			}
		}
	}
	w, ok := l.clients[client]
	if !ok || now.Sub(w.start) >= l.window {
		l.clients[client] = rateWindow{start: now, count: 1}
		return true
	}
	if w.count >= l.limit {
		return false
	}
	w.count++
	l.clients[client] = w
	return true
}
