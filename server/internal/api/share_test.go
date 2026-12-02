package api

import (
	"io"
	"net/http"
	"strings"
	"testing"

	"fitkit/server/internal/config"
)

func TestShareFlow(t *testing.T) {
	sender := signedIn(t, newTestServer(t, config.Config{DemoAnalysis: true}), "ann@example.com")
	receiver := signedIn(t, sender, "sam@example.com")

	sender.do("PUT", "/v1/me/pinterest", map[string]string{"handle": "ann"}, nil)
	var job importJSON
	sender.do("POST", "/v1/imports", nil, &job)
	eventually(t, func() bool {
		sender.do("GET", "/v1/imports/"+job.ID, nil, &job)
		return job.Status == "done"
	})
	var page struct {
		Pins []pinJSON `json:"pins"`
	}
	sender.do("GET", "/v1/pins", nil, &page)
	pin := page.Pins[0]
	if len(pin.PostID) != 10 {
		t.Fatalf("post id %q", pin.PostID)
	}

	// Before the search, the page still previews the pin.
	body := get(t, sender.base+"/app/found/"+pin.PostID, 200)
	for _, want := range []string{`property="og:image" content="` + sender.base + `/media/pins/`, `href="fitkit://app/found/` + pin.PostID + `"`} {
		if !strings.Contains(body, want) {
			t.Errorf("page missing %q", want)
		}
	}

	// The receiver can't read the pin until they open the link.
	if code := receiver.do("GET", "/v1/pins/"+pin.ID+"/analysis", nil, nil); code != 404 {
		t.Fatalf("receiver analysis before save: %d", code)
	}

	sender.do("POST", "/v1/pins/"+pin.ID+"/analysis", nil, nil)
	eventually(t, func() bool {
		var a struct{ Status string }
		sender.do("GET", "/v1/pins/"+pin.ID+"/analysis", nil, &a)
		return a.Status == "done"
	})

	body = get(t, sender.base+"/app/found/"+pin.PostID, 200)
	if !strings.Contains(body, "pieces found") {
		t.Errorf("page has no pieces:\n%s", body)
	}

	if code := (&client{t: t, base: sender.base}).do("POST", "/v1/posts/"+pin.PostID+"/save", nil, nil); code != 401 {
		t.Errorf("anonymous save: %d", code)
	}
	var shared struct {
		Pin      pinJSON `json:"pin"`
		Analysis struct {
			Status string `json:"status"`
			Result *struct {
				Items []any `json:"items"`
			} `json:"result"`
		} `json:"analysis"`
	}
	if code := receiver.do("POST", "/v1/posts/"+pin.PostID+"/save", nil, &shared); code != 200 ||
		shared.Pin.ID != pin.ID || shared.Analysis.Status != "done" || shared.Analysis.Result == nil || len(shared.Analysis.Result.Items) == 0 {
		t.Fatalf("save: %d %+v", code, shared)
	}
	var got struct{ Status string }
	if code := receiver.do("GET", "/v1/pins/"+pin.ID+"/analysis", nil, &got); code != 200 || got.Status != "done" {
		t.Fatalf("receiver analysis after save: %d %+v", code, got)
	}

	if code := receiver.do("POST", "/v1/posts/nope/save", nil, nil); code != 404 {
		t.Errorf("unknown post save: %d", code)
	}
	get(t, sender.base+"/app/found/nope", 404)
}

func get(t *testing.T, url string, want int) string {
	t.Helper()
	resp, err := http.Get(url)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != want {
		t.Fatalf("GET %s: %d", url, resp.StatusCode)
	}
	return string(data)
}
