package api

import (
	"fmt"
	"testing"
	"time"
)

func TestRateLimiterWindow(t *testing.T) {
	l := newRateLimiter(3, time.Minute)
	start := time.Unix(1_800_000_000, 0)
	for i := 0; i < 3; i++ {
		if !l.allow("a", start.Add(time.Duration(i)*time.Second)) {
			t.Fatalf("request %d refused", i)
		}
	}
	if l.allow("a", start.Add(59*time.Second)) {
		t.Fatal("fourth request in the window allowed")
	}
	if !l.allow("b", start.Add(59*time.Second)) {
		t.Fatal("other client refused")
	}
	if !l.allow("a", start.Add(time.Minute)) {
		t.Fatal("new window refused")
	}
}

func TestRateLimiterForgetsOldClients(t *testing.T) {
	l := newRateLimiter(1, time.Minute)
	start := time.Unix(1_800_000_000, 0)
	for i := 0; i < maxTrackedClients; i++ {
		l.allow(fmt.Sprint(i), start)
	}
	l.allow("late", start.Add(2*time.Minute))
	if n := len(l.clients); n != 1 {
		t.Fatalf("%d clients kept", n)
	}
}
