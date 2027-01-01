// Package idempotency implements the Idempotency-Key protocol (ERD §7.8,
// D26). The key is claimed inside the same DB transaction as the write and
// completed with the response before COMMIT: a retry replays the stored
// response, a concurrent duplicate waits for the first attempt and then
// replays it, and a failed attempt leaves no key behind.
package idempotency

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"net/http"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/store"
)

// Request identifies an idempotent request.
type Request struct {
	Key    string
	Method string
	Path   string
	Hash   []byte
}

// NewRequest builds a Request whose hash covers the method, path and the
// canonical JSON of the decoded body.
func NewRequest(key, method, path string, body any) (Request, error) {
	b, err := json.Marshal(body)
	if err != nil {
		return Request{}, err
	}
	h := sha256.New()
	h.Write([]byte(method + "\n" + path + "\n"))
	h.Write(b)
	return Request{Key: key, Method: method, Path: path, Hash: h.Sum(nil)}, nil
}

// Response is a stored (or fresh) response.
type Response struct {
	Status int
	Body   []byte
}

// Result is what a write produces.
type Result struct {
	Status       int
	Value        any
	ResourceType string
	ResourceID   uuid.UUID
}

// ErrKeyReused is returned when a key is presented with a different request.
var ErrKeyReused = httpx.NewError(http.StatusUnprocessableEntity, "idempotency_key_reused",
	"This Idempotency-Key was already used for a different request.")

// Run executes fn exactly once per (user, key) inside one DB transaction.
func Run(ctx context.Context, db ledger.Beginner, userID uuid.UUID, req Request, fn func(tx pgx.Tx) (Result, error)) (Response, error) {
	var resp Response
	err := ledger.InTx(ctx, db, func(tx pgx.Tx) error {
		q := store.New(tx)
		_, err := q.IdemClaim(ctx, store.IdemClaimParams{
			UserID: userID, Key: req.Key, RequestMethod: req.Method, RequestPath: req.Path, RequestHash: req.Hash,
		})
		if errors.Is(err, pgx.ErrNoRows) {
			// Already claimed (and committed, since the claim waited for it).
			row, err := q.IdemGet(ctx, store.IdemGetParams{UserID: userID, Key: req.Key})
			if err != nil {
				return err
			}
			if row.RequestMethod != req.Method || row.RequestPath != req.Path || !bytes.Equal(row.RequestHash, req.Hash) {
				return ErrKeyReused
			}
			if row.ResponseStatus == nil {
				return errors.New("idempotency: committed key without a response")
			}
			resp = Response{Status: int(*row.ResponseStatus), Body: row.ResponseBody}
			return nil
		}
		if err != nil {
			return err
		}
		res, err := fn(tx)
		if err != nil {
			return err
		}
		body, err := json.Marshal(res.Value)
		if err != nil {
			return err
		}
		status := int16(res.Status)
		var resType *string
		var resID *uuid.UUID
		if res.ResourceType != "" {
			resType, resID = &res.ResourceType, &res.ResourceID
		}
		if err := q.IdemComplete(ctx, store.IdemCompleteParams{
			ResponseStatus: &status, ResponseBody: body, ResourceType: resType, ResourceID: resID,
			UserID: userID, Key: req.Key,
		}); err != nil {
			return err
		}
		resp = Response{Status: res.Status, Body: body}
		return nil
	})
	return resp, err
}

// Write sends a Response.
func Write(w http.ResponseWriter, resp Response) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(resp.Status)
	_, _ = w.Write(resp.Body)
}
