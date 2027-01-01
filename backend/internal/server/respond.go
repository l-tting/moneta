package server

import (
	"net/http"

	"github.com/l-tting/moneta/backend/internal/httpx"
)

// ErrorResponse and ErrorBody are the D8 envelope, defined in httpx so domain
// modules share them. Aliased here for existing callers and tests.
type (
	ErrorResponse = httpx.ErrorResponse
	ErrorBody     = httpx.ErrorBody
)

func writeJSON(w http.ResponseWriter, status int, v any) { httpx.WriteJSON(w, status, v) }

func writeError(w http.ResponseWriter, r *http.Request, status int, code, message string) {
	httpx.WriteError(w, r, status, code, message)
}
