package api

import (
	"errors"
	"io"
	"net/http"
	"strconv"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

// maxAttachment is the largest attachment body the API accepts (50 MiB).
const maxAttachment = 50 << 20

func (s *server) putAttachment(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !validID(id) {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	body := http.MaxBytesReader(w, r.Body, maxAttachment)
	err := s.store.PutAttachment(id, body, maxAttachment, time.Now())
	var tooBig *http.MaxBytesError
	switch {
	case err == nil:
		w.WriteHeader(http.StatusCreated)
	case errors.Is(err, store.ErrExists):
		writeError(w, http.StatusConflict, "exists")
	case errors.Is(err, store.ErrTooLarge), errors.As(err, &tooBig):
		writeError(w, http.StatusRequestEntityTooLarge, "too_large")
	case errors.Is(err, store.ErrEmpty):
		writeError(w, http.StatusBadRequest, "bad_request")
	default:
		writeError(w, http.StatusInternalServerError, "internal")
	}
}

func (s *server) getAttachment(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !validID(id) {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	rc, size, err := s.store.OpenAttachment(id)
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "not_found")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	defer rc.Close()
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	w.WriteHeader(http.StatusOK)
	_, _ = io.Copy(w, rc)
}
