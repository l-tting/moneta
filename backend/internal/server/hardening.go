package server

import (
	"net/http"
	"strings"

	"github.com/l-tting/moneta/backend/internal/httpx"
)

// probeMethods are the methods checked when deciding between 404 and 405.
var probeMethods = []string{
	http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut,
	http.MethodPatch, http.MethodDelete, http.MethodOptions,
}

// notFoundOrMethodNotAllowed is the catch-all handler registered at "/".
//
// Because "/" matches every method and path, Go's ServeMux routes a request
// whose path exists under a different method here instead of writing its own
// plain-text 405. We ask the mux which other methods would match this path
// (any pattern other than the catch-all) and answer with a JSON 405 and an
// Allow header, or a JSON 404 when none would.
func notFoundOrMethodNotAllowed(mux *http.ServeMux) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var allowed []string
		for _, m := range probeMethods {
			if m == r.Method {
				continue
			}
			probe := r.Clone(r.Context())
			probe.Method = m
			if _, pattern := mux.Handler(probe); pattern != "" && pattern != "/" {
				allowed = append(allowed, m)
			}
		}
		if len(allowed) > 0 {
			w.Header().Set("Allow", strings.Join(allowed, ", "))
			writeError(w, r, http.StatusMethodNotAllowed, "method_not_allowed", "The method is not allowed for this resource.")
			return
		}
		writeError(w, r, http.StatusNotFound, "not_found", "The requested resource does not exist.")
	}
}

// noStore marks every client-API response as non-cacheable: responses carry
// financial data and tokens, which must never sit in shared or device caches.
func noStore(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/api/") {
			w.Header().Set("Cache-Control", "no-store")
			w.Header().Set("Pragma", "no-cache")
		}
		next.ServeHTTP(w, r)
	})
}

// limitBody caps every request body as defence in depth; httpx.DecodeJSON
// applies the same limit and reports it as 413 body_too_large.
func limitBody(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Body != nil && r.Body != http.NoBody {
			if r.ContentLength > httpx.MaxBodyBytes {
				httpx.WriteError(w, r, http.StatusRequestEntityTooLarge, "body_too_large", "The request body is too large.")
				return
			}
			r.Body = http.MaxBytesReader(w, r.Body, httpx.MaxBodyBytes)
		}
		next.ServeHTTP(w, r)
	})
}
