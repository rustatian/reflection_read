package server

import (
	_ "embed"
	"net/http"
)

const legalContentSecurityPolicy = "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

//go:embed legal/privacy.html
var privacyPolicyHTML []byte

//go:embed legal/support.html
var supportPageHTML []byte

func registerLegalRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /privacy", func(w http.ResponseWriter, _ *http.Request) {
		writeHTMLPage(w, privacyPolicyHTML)
	})
	mux.HandleFunc("GET /support", func(w http.ResponseWriter, _ *http.Request) {
		writeHTMLPage(w, supportPageHTML)
	})
}

func writeHTMLPage(w http.ResponseWriter, body []byte) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "public, max-age=3600")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Content-Security-Policy", legalContentSecurityPolicy)
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(body)
}
