package api

import (
	"fmt"
	"net/http/httptest"
	"testing"
	"time"
)

var t0 = time.Unix(1_800_000_000, 0)

func TestRateLimiterCountsFailuresOnly(t *testing.T) {
	l := newRateLimiter(3, time.Minute, 100)
	// Allowed requests that do not fail never use the budget.
	for i := 0; i < 50; i++ {
		if !l.allow("a", t0) {
			t.Fatalf("request %d refused", i)
		}
	}
	for i := 0; i < 3; i++ {
		if !l.allow("a", t0.Add(time.Duration(i)*time.Second)) {
			t.Fatalf("failure %d refused", i)
		}
		l.fail("a", t0.Add(time.Duration(i)*time.Second))
	}
	if l.allow("a", t0.Add(59*time.Second)) {
		t.Fatal("allowed after three failures in the window")
	}
	if !l.allow("b", t0.Add(59*time.Second)) {
		t.Fatal("other client refused")
	}
	if !l.allow("a", t0.Add(time.Minute)) {
		t.Fatal("refused in a new window")
	}
}

func TestRateLimiterFullFailsClosed(t *testing.T) {
	l := newRateLimiter(3, time.Minute, 2)
	l.fail("a", t0)
	l.fail("b", t0.Add(time.Second))
	// Full, and nothing has expired: a new client is refused, known clients go on.
	if l.allow("c", t0.Add(10*time.Second)) {
		t.Fatal("new client allowed while full")
	}
	l.fail("c", t0.Add(10*time.Second))
	if len(l.clients) != 2 {
		t.Fatalf("%d clients tracked", len(l.clients))
	}
	if !l.allow("a", t0.Add(10*time.Second)) {
		t.Fatal("known client refused")
	}
	// After the window the sweep frees room.
	if !l.allow("c", t0.Add(time.Minute+time.Second)) {
		t.Fatal("new client refused after the window")
	}
	l.fail("c", t0.Add(time.Minute+time.Second))
	if _, ok := l.clients["c"]; !ok || len(l.clients) != 1 {
		t.Fatalf("clients %v", l.clients)
	}
}

func TestRateLimiterSweepsOncePerWindow(t *testing.T) {
	l := newRateLimiter(1, time.Minute, 10_000)
	for i := 0; i < 1000; i++ {
		l.fail(fmt.Sprint(i), t0)
	}
	for i := 0; i < 1000; i++ {
		l.allow(fmt.Sprint("x", i), t0.Add(time.Duration(i)*time.Millisecond))
	}
	if l.sweeps != 0 {
		t.Fatalf("%d sweeps inside the first window", l.sweeps)
	}
	for i := 0; i < 1000; i++ {
		l.allow("late", t0.Add(time.Minute+time.Duration(i)*time.Millisecond))
	}
	if l.sweeps != 1 {
		t.Fatalf("%d sweeps in the second window", l.sweeps)
	}
	if len(l.clients) != 0 {
		t.Fatalf("%d expired clients kept", len(l.clients))
	}
}

func TestClientKeyGroupsIPv6By64(t *testing.T) {
	key := func(remote string) string {
		r := httptest.NewRequest("POST", "/v1/proof", nil)
		r.RemoteAddr = remote
		return clientKey(r)
	}
	if a, b := key("[2001:db8:1:2::5]:443"), key("[2001:db8:1:2:ffff::1]:80"); a != b {
		t.Fatalf("same /64: %q %q", a, b)
	}
	if a, b := key("[2001:db8:1:2::5]:443"), key("[2001:db8:1:3::5]:443"); a == b {
		t.Fatalf("other /64: %q", a)
	}
	if got := key("198.51.100.7:4000"); got != "198.51.100.7" {
		t.Fatalf("ipv4 %q", got)
	}
	if got := key("[::ffff:198.51.100.7]:4000"); got != "198.51.100.7" {
		t.Fatalf("mapped %q", got)
	}
	if a, b := key("[fe80::1%en0]:1"), key("[fe80::2%en1]:1"); a != b {
		t.Fatalf("zones: %q %q", a, b)
	}
	if got := key("not an address"); got != "not an address" {
		t.Fatalf("fallback %q", got)
	}
}
