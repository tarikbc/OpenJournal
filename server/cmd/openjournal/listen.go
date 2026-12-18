package main

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"time"

	"github.com/tarikbc/openjournal/server/internal/api"
	"github.com/tarikbc/openjournal/server/internal/store"
)

// listener is one HTTP server of serve, with the variable that sets its address.
type listener struct {
	env string // OPENJOURNAL_LISTEN or OPENJOURNAL_HOME_LISTEN
	srv *http.Server
}

// listenAddrs reads OPENJOURNAL_LISTEN (default :8096) and OPENJOURNAL_HOME_LISTEN (no default). Only the home
// listener gives proofs (POST /v1/proof), so without it no listener does and the app stays on its away address.
func listenAddrs() (addr, homeAddr string, err error) {
	addr = os.Getenv("OPENJOURNAL_LISTEN")
	if addr == "" {
		addr = ":8096"
	}
	homeAddr = os.Getenv("OPENJOURNAL_HOME_LISTEN")
	if homeAddr == "" {
		return addr, "", nil
	}
	_, port, err := net.SplitHostPort(homeAddr)
	if n, perr := strconv.Atoi(port); err != nil || perr != nil || n < 1 || n > 65535 {
		return "", "", fmt.Errorf(
			"OPENJOURNAL_HOME_LISTEN must be [host]:port with a port 1-65535, for example :8097, got %q", homeAddr)
	}
	if homeAddr == addr {
		return "", "", fmt.Errorf("OPENJOURNAL_HOME_LISTEN must not be the OPENJOURNAL_LISTEN address, got %q for both", addr)
	}
	return addr, homeAddr, nil
}

// newListeners returns the main listener's server and, when homeAddr is set, the home listener's. Both serve one API
// handler, so they share the store, the proof failure limit and the pairing lock, with the same timeouts. Only the
// home listener gives proofs.
func newListeners(st *store.Store, addr, homeAddr string, logOut io.Writer) []listener {
	h := api.New(st, version)
	ls := []listener{{env: "OPENJOURNAL_LISTEN", srv: newServer(addr, requestLog(logOut, h))}}
	if homeAddr != "" {
		ls = append(ls, listener{env: "OPENJOURNAL_HOME_LISTEN", srv: newServer(homeAddr, requestLog(logOut, api.Home(h)))})
	}
	return ls
}

// newServer returns the HTTP server for addr. No Read/WriteTimeout: 50 MiB uploads over a slow link must not be cut.
func newServer(addr string, h http.Handler) *http.Server {
	return &http.Server{
		Addr:              addr,
		Handler:           h,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
}

// bind opens the network listener of each server before any serves, so a bad or busy address stops the start with an
// error that names its variable. On an error it closes the listeners it opened.
func bind(ls []listener) ([]net.Listener, error) {
	var nls []net.Listener
	for _, l := range ls {
		nl, err := net.Listen("tcp", l.srv.Addr)
		if err != nil {
			for _, o := range nls {
				o.Close()
			}
			return nil, fmt.Errorf("%s: %w", l.env, err)
		}
		nls = append(nls, nl)
	}
	return nls, nil
}
