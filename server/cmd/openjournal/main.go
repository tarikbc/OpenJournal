// Command openjournal runs the OpenJournal server.
package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"github.com/tarikbc/openjournal/server/internal/api"
	"github.com/tarikbc/openjournal/server/internal/store"
)

const version = "0.1.0"

const usage = "usage: openjournal serve | invite | devices | revoke <id>"

func main() {
	if len(os.Args) < 2 {
		log.Fatal(usage)
	}
	cmd := os.Args[1]
	switch cmd {
	case "serve", "invite", "devices":
	case "revoke":
		if len(os.Args) != 3 {
			log.Fatal("usage: openjournal revoke <id>")
		}
	default:
		log.Fatal(usage)
	}

	st, err := openStore()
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
		log.Printf("openjournal %s listening on %s", version, addr)
		log.Fatal(http.ListenAndServe(addr, api.New(st, version)))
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
			fmt.Printf("%s  %s  %s  %s  %t\n", d.ID, d.Name,
				d.CreatedAt.Format(time.RFC3339), d.LastSeenAt.Format(time.RFC3339), d.Revoked)
		}
	case "revoke":
		if err := st.RevokeDevice(os.Args[2], time.Now()); err != nil {
			log.Fatal(err)
		}
		fmt.Println("revoked", os.Args[2])
	}
}

func openStore() (*store.Store, error) {
	dir := os.Getenv("OPENJOURNAL_DATA")
	if dir == "" {
		dir = "/data"
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	return store.Open(filepath.Join(dir, "openjournal.sqlite"))
}
