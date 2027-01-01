package auth

import (
	"math"
	"sync"
	"time"
)

// rateLimiter is a fixed-window counter keyed by string (client IP or email).
//
// It is in-memory and per process: correct for the single-instance MVP
// deployment (A14), but limits reset on restart and are not shared between
// replicas. Move it to PostgreSQL (or the proxy) before running more than one
// API instance.
type rateLimiter struct {
	mu     sync.Mutex
	limit  int
	window time.Duration
	now    func() time.Time
	hits   map[string]*window
}

type window struct {
	start time.Time
	count int
}

func newRateLimiter(limit int, w time.Duration, now func() time.Time) *rateLimiter {
	return &rateLimiter{limit: limit, window: w, now: now, hits: make(map[string]*window)}
}

// blocked reports whether key has used up its window, and if so how long
// until it resets.
func (l *rateLimiter) blocked(key string) (bool, time.Duration) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	w, ok := l.hits[key]
	if !ok || now.Sub(w.start) >= l.window {
		return false, 0
	}
	if w.count >= l.limit {
		return true, w.start.Add(l.window).Sub(now)
	}
	return false, 0
}

// add records one hit for key.
func (l *rateLimiter) add(key string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := l.now()
	if len(l.hits) > 10000 {
		l.prune(now)
	}
	w, ok := l.hits[key]
	if !ok || now.Sub(w.start) >= l.window {
		l.hits[key] = &window{start: now, count: 1}
		return
	}
	w.count++
}

func (l *rateLimiter) prune(now time.Time) {
	for k, w := range l.hits {
		if now.Sub(w.start) >= l.window {
			delete(l.hits, k)
		}
	}
}

func retryAfterSeconds(d time.Duration) int {
	return int(math.Max(1, math.Ceil(d.Seconds())))
}
