package api

import (
	"errors"
	"html/template"
	"net/http"
	"strconv"
	"strings"
	"time"

	"fitkit/server/internal/analyze"
	"fitkit/server/internal/store"
)

// Share links have the form <server>/app/found/<post id>. The server part is
// whatever host the request came in on, so the same build works on a LAN
// address in development and on fitkit.space in production.
//
// Every analysis is stored once per pin, so whoever opens a shared fit reads
// the finds the sender's search already paid for; nothing here starts the
// pipeline.

const sharePath = "/app/found/"

// appScheme opens the iOS app from the web page.
const appScheme = "fitkit://app/found/"

func (s *Server) shareRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET "+sharePath+"{postId}", s.sharePage)
	mux.HandleFunc("POST /v1/posts/{postId}/save", s.authed(s.saveSharedPost))
	mux.HandleFunc("GET /.well-known/apple-app-site-association", s.appSiteAssociation)
}

// saveSharedPost adds a shared fit to the caller's pins and returns it with
// its stored analysis, so the app opens it like any pin of their own.
func (s *Server) saveSharedPost(w http.ResponseWriter, r *http.Request, sess session) {
	pin, err := s.Store.PinByPostID(r.Context(), r.PathValue("postId"))
	if errors.Is(err, store.ErrNotFound) {
		writeError(w, http.StatusNotFound, "not_found", "This fit isn't on Fitkit anymore.")
		return
	}
	if err != nil {
		s.internal(w, r, err)
		return
	}
	now := time.Now()
	if err := s.Store.SavePinForUser(r.Context(), sess.user.ID, pin.ID, now); err != nil {
		s.internal(w, r, err)
		return
	}
	// Someone who removed this pin earlier and opens a link to it wants it back.
	if err := s.Store.SetPinHidden(r.Context(), sess.user.ID, pin.ID, false); err != nil {
		s.internal(w, r, err)
		return
	}
	pin.SavedAt = now
	st, err := s.Analysis.Get(r.Context(), pin.ID)
	if errors.Is(err, store.ErrNotFound) {
		st, err = analyze.Status{Status: "none"}, nil
	}
	if err != nil {
		s.internal(w, r, err)
		return
	}
	analysis := map[string]any{"pinId": pin.ID, "status": st.Status, "result": st.Result, "error": nil}
	if st.ErrorCode != "" {
		analysis["error"] = apiError{Code: st.ErrorCode, Message: st.ErrorMessage}
	}
	writeJSON(w, http.StatusOK, map[string]any{"pin": pinsJSON([]store.Pin{pin})[0], "analysis": analysis})
}

// publicBase is the scheme and host the request reached us on, honoring a
// reverse proxy's forwarded headers.
func publicBase(r *http.Request) string {
	scheme := "http"
	if r.TLS != nil {
		scheme = "https"
	}
	if p := r.Header.Get("X-Forwarded-Proto"); p == "http" || p == "https" {
		scheme = p
	}
	host := r.Host
	if h := r.Header.Get("X-Forwarded-Host"); h != "" {
		host = strings.TrimSpace(strings.Split(h, ",")[0])
	}
	return scheme + "://" + host
}

func absolute(base, path string) string {
	if path == "" || strings.HasPrefix(path, "http://") || strings.HasPrefix(path, "https://") {
		return path
	}
	return base + path
}

type sharePiece struct {
	Label    string
	Image    string
	Title    string
	Merchant string
	Price    string
	URL      string
}

type sharePageData struct {
	Title       string
	Description string
	PageURL     string
	ImageURL    string
	Width       int
	Height      int
	// AppURL uses the app's own scheme, which html/template would
	// otherwise rewrite as unsafe.
	AppURL template.URL
	Total  string
	Status string
	Pieces []sharePiece
}

func (s *Server) sharePage(w http.ResponseWriter, r *http.Request) {
	postID := r.PathValue("postId")
	pin, err := s.Store.PinByPostID(r.Context(), postID)
	if errors.Is(err, store.ErrNotFound) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.WriteHeader(http.StatusNotFound)
		_ = notFoundTemplate.Execute(w, nil)
		return
	}
	if err != nil {
		s.internal(w, r, err)
		return
	}
	base := publicBase(r)
	data := sharePageData{
		Title:    displayTitle(pin.Title),
		PageURL:  base + sharePath + pin.PostID,
		ImageURL: base + "/media/pins/" + pin.ImageFile,
		Width:    pin.Width,
		Height:   pin.Height,
		AppURL:   template.URL(appScheme + pin.PostID),
		Status:   "none",
	}
	st, err := s.Analysis.Get(r.Context(), pin.ID)
	if err != nil && !errors.Is(err, store.ErrNotFound) {
		s.internal(w, r, err)
		return
	}
	if err == nil {
		data.Status = string(st.Status)
	}
	if st.Result != nil {
		for _, item := range st.Result.Items {
			p := sharePiece{Label: item.Label, Image: absolute(base, item.CropURL)}
			if len(item.Listings) > 0 {
				l := item.Listings[0]
				p.Title, p.Merchant, p.Price, p.URL = l.Title, l.Merchant, l.Price, l.URL
				if p.Image == "" {
					p.Image = absolute(base, l.ThumbnailURL)
				}
			}
			data.Pieces = append(data.Pieces, p)
		}
		data.Total = outfitTotal(st.Result.Items)
	}
	data.Description = shareDescription(len(data.Pieces), data.Total)

	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	// Short, so a preview fetched mid-search picks up the finds soon after.
	w.Header().Set("Cache-Control", "public, max-age=60")
	if err := shareTemplate.Execute(w, data); err != nil {
		s.Log.Warn("render share page", "post", postID, "err", err)
	}
}

func displayTitle(title string) string {
	t := strings.TrimSpace(title)
	switch {
	case t == "":
		return "A fit on Fitkit"
	case strings.EqualFold(t, "Quick Saves"):
		return "Saved Post"
	}
	return t
}

func shareDescription(pieces int, total string) string {
	switch {
	case pieces == 0:
		return "Shop this fit on Fitkit."
	case pieces == 1 && total != "":
		return "1 piece found · " + total + " · Shop this fit on Fitkit."
	case pieces == 1:
		return "1 piece found · Shop this fit on Fitkit."
	case total != "":
		return strconv.Itoa(pieces) + " pieces found · " + total + " · Shop this fit on Fitkit."
	}
	return strconv.Itoa(pieces) + " pieces found · Shop this fit on Fitkit."
}

// outfitTotal adds each piece's best match the way the app does: plain
// numbers, no currency conversion, the symbol of the first priced piece.
func outfitTotal(items []analyze.Item) string {
	var sum float64
	symbol, priced := "", false
	for _, item := range items {
		if len(item.Listings) == 0 {
			continue
		}
		l := item.Listings[0]
		v, ok := priceAmount(l)
		if !ok {
			continue
		}
		if !priced {
			if i := strings.IndexAny(l.Price, "0123456789"); i >= 0 {
				symbol = strings.TrimSpace(l.Price[:i])
			}
			priced = true
		}
		sum += v
	}
	if !priced {
		return ""
	}
	return symbol + groupThousands(int64(sum+0.5))
}

func priceAmount(l analyze.Listing) (float64, bool) {
	if l.PriceValue != nil {
		return *l.PriceValue, true
	}
	i := strings.IndexAny(l.Price, "0123456789")
	if i < 0 {
		return 0, false
	}
	end := i
	for end < len(l.Price) && strings.ContainsRune("0123456789.,", rune(l.Price[end])) {
		end++
	}
	v, err := strconv.ParseFloat(strings.ReplaceAll(l.Price[i:end], ",", ""), 64)
	return v, err == nil
}

func groupThousands(n int64) string {
	s := strconv.FormatInt(n, 10)
	for i := len(s) - 3; i > 0; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return s
}

// appSiteAssociation lets iOS open share links in the app (universal links).
// iOS only fetches it over HTTPS from a real domain, and only for an app with
// the matching Associated Domains entitlement.
func (s *Server) appSiteAssociation(w http.ResponseWriter, r *http.Request) {
	if s.AppleAppID == "" {
		http.NotFound(w, r)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"applinks": map[string]any{
			"details": []map[string]any{{
				"appIDs":     []string{s.AppleAppID},
				"components": []map[string]string{{"/": sharePath + "*"}},
			}},
		},
	})
}

var notFoundTemplate = template.Must(template.New("notfound").Parse(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Fit not found · Fitkit</title>
<style>body{font:17px -apple-system,system-ui,sans-serif;background:#0b0b0c;color:#f2f2f2;display:grid;place-items:center;min-height:100vh;margin:0;text-align:center}p{color:#9a9aa0}</style>
</head><body><div><h1>This fit isn't here</h1><p>The link may be mistyped, or the fit was removed.</p></div></body></html>`))

var shareTemplate = template.Must(template.New("share").Parse(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{{.Title}} · Fitkit</title>
<meta name="description" content="{{.Description}}">
<link rel="canonical" href="{{.PageURL}}">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Fitkit">
<meta property="og:title" content="{{.Title}}">
<meta property="og:description" content="{{.Description}}">
<meta property="og:url" content="{{.PageURL}}">
<meta property="og:image" content="{{.ImageURL}}">
{{if .Width}}<meta property="og:image:width" content="{{.Width}}">
<meta property="og:image:height" content="{{.Height}}">{{end}}
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{{.Title}}">
<meta name="twitter:description" content="{{.Description}}">
<meta name="twitter:image" content="{{.ImageURL}}">
<style>
:root{color-scheme:dark}
*{box-sizing:border-box}
body{margin:0;font:16px/1.4 -apple-system,system-ui,sans-serif;background:#0b0b0c;color:#f2f2f2}
main{max-width:560px;margin:0 auto;padding:20px 16px 120px}
.hero{width:100%;height:auto;max-height:60vh;object-fit:contain;border-radius:18px;display:block;background:#1c1c1e}
h1{font:600 26px/1.2 ui-serif,Georgia,serif;margin:18px 0 4px}
.sub{color:#9a9aa0;margin:0 0 20px}
.total{font-weight:700;color:#f2f2f2}
ul{list-style:none;padding:0;margin:0;background:#1c1c1e;border-radius:14px;overflow:hidden}
li+li{border-top:.5px solid #333}
a.row{display:flex;gap:12px;align-items:center;padding:12px;color:inherit;text-decoration:none}
.row img,.ph{width:52px;height:52px;border-radius:10px;object-fit:cover;background:#2c2c2e;flex:none}
.txt{flex:1;min-width:0}
.lbl{font-weight:600}
.meta{color:#9a9aa0;font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.price{font-weight:600;font-variant-numeric:tabular-nums}
.note{color:#9a9aa0;text-align:center;padding:24px 12px}
.open{position:fixed;left:16px;right:16px;bottom:20px;max-width:528px;margin:0 auto;display:block;text-align:center;background:#fff;color:#000;font-weight:600;font-size:17px;padding:17px;border-radius:999px;text-decoration:none}
</style>
</head>
<body>
<main>
<img class="hero" src="{{.ImageURL}}" alt="{{.Title}}"{{if .Width}} width="{{.Width}}" height="{{.Height}}"{{end}}>
<h1>{{.Title}}</h1>
<p class="sub">{{if .Pieces}}{{len .Pieces}} piece{{if ne (len .Pieces) 1}}s{{end}} found{{if .Total}} · <span class="total">{{.Total}}</span>{{end}}{{else}}Found on Fitkit{{end}}</p>
{{if .Pieces}}<ul>
{{range .Pieces}}<li><a class="row" {{if .URL}}href="{{.URL}}" rel="noopener nofollow" target="_blank"{{end}}>
{{if .Image}}<img src="{{.Image}}" alt="" loading="lazy">{{else}}<div class="ph"></div>{{end}}
<div class="txt"><div class="lbl">{{.Label}}</div>{{if .Merchant}}<div class="meta">{{.Merchant}}{{if .Title}} · {{.Title}}{{end}}</div>{{end}}</div>
{{if .Price}}<div class="price">{{.Price}}</div>{{end}}
</a></li>
{{end}}</ul>
{{else if or (eq .Status "running") (eq .Status "queued")}}<p class="note">Fitkit is still finding the pieces. Check back in a minute.</p>
{{else}}<p class="note">Open this fit in Fitkit to shop its pieces.</p>{{end}}
</main>
<a class="open" href="{{.AppURL}}">Open in Fitkit</a>
</body>
</html>`))
