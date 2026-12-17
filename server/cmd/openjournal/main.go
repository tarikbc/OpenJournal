// Command openjournal runs the OpenJournal server.
package main

import (
	"log"
	"net/http"
	"os"

	"github.com/tarikbc/openjournal/server/internal/api"
)

const version = "0.1.0"

func main() {
	if len(os.Args) < 2 || os.Args[1] != "serve" {
		log.Fatal("usage: openjournal serve")
	}
	addr := os.Getenv("OPENJOURNAL_LISTEN")
	if addr == "" {
		addr = ":8096"
	}
	log.Printf("openjournal %s listening on %s", version, addr)
	log.Fatal(http.ListenAndServe(addr, api.New(nil, version)))
}
