// Command openjournal runs the OpenJournal server.
package main

import (
	"context"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/tarikbc/openjournal/server/internal/api"
	"github.com/tarikbc/openjournal/server/internal/store"
)

const version = "0.1.0"

const usage = "usage: openjournal serve | invite | devices | revoke <id> | keyring-reset\n" +
	"  keyring-reset deletes the keyring only while no entries and no attachments exist"

func usageExit(msg string) {
	fmt.Fprintln(os.Stderr, msg)
	os.Exit(2)
}

func main() {
	if len(os.Args) < 2 {
		usageExit(usage)
	}
	cmd := os.Args[1]
	switch cmd {
	case "serve", "invite", "devices", "keyring-reset":
	case "revoke":
		if len(os.Args) != 3 {
			usageExit("usage: openjournal revoke <id>")
		}
	default:
		usageExit(usage)
	}

	hour := 0
	if cmd == "serve" {
		var err error
		if hour, err = snapshotHour(); err != nil {
			log.Fatal(err)
		}
	}

	dataDir := dataDirectory()
	st, err := openStore(dataDir)
	if err != nil {
		log.Fatal(err)
	}
	defer st.Close()

	switch cmd {
	case "serve":
		addr := os.Getenv("OPENJOURNAL_LISTEN")
		if addr == "" {
			addr = ":8096"
		}
		serve(st, addr, dataDir, hour)
	case "invite":
		code, err := st.CreateInvite(time.Now())
		if err != nil {
			log.Fatal(err)
		}
		fmt.Println(code)
	case "devices":
		ds, err := st.ListDevices()
		if err != nil {
			log.Fatal(err)
		}
		fmt.Println("id  name  created  last-seen  revoked")
		for _, d := range ds {
			fmt.Printf("%s  %q  %s  %s  %t\n", d.ID, d.Name,
				d.CreatedAt.Format(time.RFC3339), d.LastSeenAt.Format(time.RFC3339), d.Revoked)
		}
	case "revoke":
		if err := st.RevokeDevice(os.Args[2], time.Now()); err != nil {
			log.Fatal(err)
		}
		fmt.Println("revoked", os.Args[2])
	case "keyring-reset":
		if code := keyringReset(st, os.Stdout, os.Stderr); code != 0 {
			st.Close()
			os.Exit(code)
		}
	}
}

func dataDirectory() string {
	if dir := os.Getenv("OPENJOURNAL_DATA"); dir != "" {
		return dir
	}
	return "/data"
}

func openStore(dir string) (*store.Store, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	return store.Open(filepath.Join(dir, "openjournal.sqlite"))
}

// serve runs the HTTP server and the snapshot loop until SIGINT or SIGTERM,
// then shuts down gracefully. The caller closes the store afterwards.
func serve(st *store.Store, addr, dataDir string, hour int) {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	// No Read/WriteTimeout: 50 MiB uploads over a slow link must not be cut.
	srv := &http.Server{
		Addr:              addr,
		Handler:           requestLog(os.Stdout, api.New(st, version)),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
	errc := make(chan error, 1)
	go func() { errc <- srv.ListenAndServe() }()
	log.Printf("openjournal %s listening on %s", version, addr)

	snapDone := make(chan struct{})
	go func() {
		defer close(snapDone)
		runSnapshots(ctx, st, dataDir, hour)
	}()

	exit := 0
	select {
	case err := <-errc:
		log.Printf("server error: %v", err)
		exit = 1
		stop()
	case <-ctx.Done():
		log.Print("shutting down")
	}
	shutCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if err := srv.Shutdown(shutCtx); err != nil {
		log.Printf("shutdown: %v", err)
	}
	<-snapDone
	if err := st.Close(); err != nil {
		log.Printf("close: %v", err)
	}
	os.Exit(exit)
}
