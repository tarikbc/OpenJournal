package api

import (
	"encoding/json"
	"errors"
	"net/http"
	"time"

	"github.com/tarikbc/openjournal/server/internal/store"
)

// maxJSONBody is the largest JSON request body the API accepts.
const maxJSONBody = 2 << 20

type keyringBody struct {
	KeyVersion uint32 `json:"keyVersion"`
	Wrapped    []byte `json:"wrapped"`
}

func (s *server) getKeyring(w http.ResponseWriter, r *http.Request) {
	k, ok, err := s.store.GetKeyring()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	if !ok {
		writeError(w, http.StatusNotFound, "not_found")
		return
	}
	writeJSON(w, http.StatusOK, keyringBody{KeyVersion: k.KeyVersion, Wrapped: k.Wrapped})
}

func (s *server) putKeyring(w http.ResponseWriter, r *http.Request) {
	var req keyringBody
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxJSONBody)).Decode(&req); err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			writeError(w, http.StatusRequestEntityTooLarge, "too_large")
			return
		}
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	if req.KeyVersion == 0 || len(req.Wrapped) == 0 {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	err := s.store.CreateKeyring(store.Keyring{KeyVersion: req.KeyVersion, Wrapped: req.Wrapped}, time.Now())
	if errors.Is(err, store.ErrExists) {
		writeError(w, http.StatusConflict, "exists")
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal")
		return
	}
	writeJSON(w, http.StatusCreated, keyringBody{KeyVersion: req.KeyVersion, Wrapped: req.Wrapped})
}
