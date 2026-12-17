package api

import (
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

const (
	maxBlob      = 1 << 20
	defaultLimit = 200
	maxLimit     = 1000
)

type putEntryBody struct {
	Revision int64  `json:"revision"`
	Blob     []byte `json:"blob"`
}

func (s *server) putEntry(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !validID(id) {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	var req putEntryBody
	if !decodeJSON(w, r, &req) {
		return
	}
	if req.Revision < 1 || len(req.Blob) == 0 {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	if len(req.Blob) > maxBlob {
		writeError(w, http.StatusRequestEntityTooLarge, "too_large")
		return
	}
	seq, err := s.store.PutEntry(id, uint64(req.Revision), req.Blob, time.Now())
	var conflict *store.ConflictError
	if errors.As(err, &conflict) {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "conflict", "currentRevision": conflict.Current})
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	feedID, err := s.store.FeedID()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"revision": req.Revision, "seq": seq, "feedId": feedID})
}

type changeBody struct {
	ID       string `json:"id"`
	Revision uint64 `json:"revision"`
	Seq      int64  `json:"seq"`
	Blob     []byte `json:"blob"`
}

func (s *server) getChanges(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	since := int64(0)
	if v := q.Get("since"); v != "" {
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil || n < 0 {
			writeError(w, http.StatusBadRequest, "bad_request")
			return
		}
		since = n
	}
	limit := defaultLimit
	if v := q.Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 {
			writeError(w, http.StatusBadRequest, "bad_request")
			return
		}
		limit = min(n, maxLimit)
	}
	feedID, err := s.store.FeedID()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	changes, cursor, more, err := s.store.Changes(since, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	out := make([]changeBody, len(changes))
	for i, c := range changes {
		out[i] = changeBody{ID: c.ID, Revision: c.Revision, Seq: c.Seq, Blob: c.Blob}
	}
	writeJSON(w, http.StatusOK, map[string]any{"changes": out, "cursor": cursor, "feedId": feedID, "more": more})
}
