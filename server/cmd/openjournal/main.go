// Command openjournal runs the OpenJournal server.
package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"syscall"
	"time"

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
	addr, homeAddr := "", ""
	if cmd == "serve" {
		var err error
		if hour, err = snapshotHour(); err != nil {
			log.Fatal(err)
		}
		if addr, homeAddr, err = listenAddrs(); err != nil {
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
		serve(st, addr, homeAddr, dataDir, hour)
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

// serve runs the HTTP servers (the main listener on addr, and the home listener on homeAddr when it is set) and the
// snapshot loop until SIGINT or SIGTERM or until either server fails, then shuts both down gracefully.
func serve(st *store.Store, addr, homeAddr, dataDir string, hour int) {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	ls := newListeners(st, addr, homeAddr, os.Stdout)
	nls, err := bind(ls)
	if err != nil {
		st.Close()
		log.Fatal(err)
	}
	errc := make(chan error, len(ls))
	for i, l := range ls {
		go func() { errc <- fmt.Errorf("%s: %w", l.env, l.srv.Serve(nls[i])) }()
	}
	log.Printf("openjournal %s listening on %s", version, addr)
	if homeAddr != "" {
		log.Printf("home listener (gives proofs) on %s", homeAddr)
	} else {
		log.Print("OPENJOURNAL_HOME_LISTEN is not set: no listener gives proofs")
	}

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
	var wg sync.WaitGroup
	for _, l := range ls {
		wg.Go(func() {
			if err := l.srv.Shutdown(shutCtx); err != nil {
				log.Printf("shutdown %s: %v", l.env, err)
			}
		})
	}
	wg.Wait()
	<-snapDone
	if err := st.Close(); err != nil {
		log.Printf("close: %v", err)
	}
	os.Exit(exit)
}
