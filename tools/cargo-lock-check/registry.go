package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	defaultIndexURL = "https://index.crates.io"
	defaultAPIURL   = "https://crates.io"
	// crates.io's data-access policy asks API clients to identify themselves.
	userAgent = "wrangle-cargo-lock-check (https://github.com/TomHennen/wrangle)"
	// crates.io's data-access policy: at most one API request per second.
	apiInterval      = time.Second
	indexWorkers     = 8
	maxAttempts      = 4
	maxResponseBytes = 64 << 20
	historyPageSize  = 25
)

var cksumRe = regexp.MustCompile(`^[0-9a-f]{64}$`)

var crateNameRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`)

type publishedVersion struct {
	Num          string          `json:"num"`
	CreatedAt    time.Time       `json:"created_at"`
	TrustpubData json.RawMessage `json:"trustpub_data"`
}

func (v publishedVersion) trusted() bool {
	t := bytes.TrimSpace(v.TrustpubData)
	return len(t) > 0 && !bytes.Equal(t, []byte("null"))
}

type indexVersion struct {
	// published is zero when the entry carries no publish time.
	published time.Time
	cksum     string
}

type registry interface {
	// indexVersions maps crate -> version -> its sparse-index entry.
	indexVersions(names map[string]bool) (map[string]map[string]indexVersion, error)
	// publishHistory lists a crate's most recently published versions.
	publishHistory(name string) ([]publishedVersion, error)
}

type httpRegistry struct {
	indexURL, apiURL string
	client           *http.Client
	apiInterval      time.Duration
	retryBase        time.Duration
	lastAPI          time.Time
}

func newHTTPRegistry(indexURL, apiURL string) *httpRegistry {
	return &httpRegistry{
		indexURL:    strings.TrimRight(indexURL, "/"),
		apiURL:      strings.TrimRight(apiURL, "/"),
		client:      &http.Client{Timeout: 30 * time.Second},
		apiInterval: apiInterval,
		retryBase:   2 * time.Second,
	}
}

// indexPath is the sparse-index file path for a crate name.
func indexPath(name string) string {
	n := strings.ToLower(name)
	switch len(n) {
	case 1:
		return "1/" + n
	case 2:
		return "2/" + n
	case 3:
		return "3/" + n[:1] + "/" + n
	default:
		return n[:2] + "/" + n[2:4] + "/" + n
	}
}

// get returns the body of a 200 response, nil for a 404, and retries
// throttling and server errors.
func (r *httpRegistry) get(rawURL string) ([]byte, error) {
	var lastErr error
	for attempt := 0; attempt < maxAttempts; attempt++ {
		if attempt > 0 {
			time.Sleep(r.retryBase << (attempt - 1))
		}
		req, err := http.NewRequest(http.MethodGet, rawURL, nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("User-Agent", userAgent)
		resp, err := r.client.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		body, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes+1))
		resp.Body.Close()
		switch {
		case err != nil:
			lastErr = err
		case len(body) > maxResponseBytes:
			return nil, fmt.Errorf("GET %s: response larger than %d bytes", rawURL, maxResponseBytes)
		case resp.StatusCode == http.StatusOK:
			return body, nil
		case resp.StatusCode == http.StatusNotFound:
			return nil, nil
		case resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500:
			lastErr = fmt.Errorf("HTTP %d", resp.StatusCode)
			if s, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil && s > 0 && s <= 60 {
				time.Sleep(time.Duration(s) * time.Second)
			}
		default:
			return nil, fmt.Errorf("GET %s: HTTP %d", rawURL, resp.StatusCode)
		}
	}
	return nil, fmt.Errorf("GET %s: %w (after %d attempts)", rawURL, lastErr, maxAttempts)
}

func (r *httpRegistry) crateIndex(name string) (map[string]indexVersion, error) {
	rawURL := r.indexURL + "/" + indexPath(name)
	body, err := r.get(rawURL)
	if err != nil {
		return nil, err
	}
	versions := map[string]indexVersion{}
	sc := bufio.NewScanner(bytes.NewReader(body))
	sc.Buffer(make([]byte, 0, 1<<20), maxResponseBytes)
	for sc.Scan() {
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var e struct {
			Vers    string     `json:"vers"`
			Cksum   string     `json:"cksum"`
			Pubtime *time.Time `json:"pubtime"`
		}
		if err := json.Unmarshal(line, &e); err != nil {
			return nil, fmt.Errorf("%s: malformed index entry: %w", rawURL, err)
		}
		if !cksumRe.MatchString(e.Cksum) {
			return nil, fmt.Errorf("%s: version %s has no SHA-256 `cksum`", rawURL, e.Vers)
		}
		v := indexVersion{cksum: e.Cksum}
		if e.Pubtime != nil {
			v.published = *e.Pubtime
		}
		versions[e.Vers] = v
	}
	return versions, sc.Err()
}

func (r *httpRegistry) indexVersions(names map[string]bool) (map[string]map[string]indexVersion, error) {
	var (
		mu       sync.Mutex
		wg       sync.WaitGroup
		firstErr error
		failed   atomic.Bool
		out      = map[string]map[string]indexVersion{}
		work     = make(chan string)
	)
	for i := 0; i < indexWorkers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for name := range work {
				if failed.Load() {
					continue
				}
				versions, err := r.crateIndex(name)
				mu.Lock()
				if err != nil && firstErr == nil {
					firstErr = err
					failed.Store(true)
				}
				out[name] = versions
				mu.Unlock()
			}
		}()
	}
	for _, name := range sortedKeys(names) {
		if failed.Load() {
			break
		}
		work <- name
	}
	close(work)
	wg.Wait()
	return out, firstErr
}

func (r *httpRegistry) publishHistory(name string) ([]publishedVersion, error) {
	if wait := r.apiInterval - time.Since(r.lastAPI); wait > 0 {
		time.Sleep(wait)
	}
	rawURL := fmt.Sprintf("%s/api/v1/crates/%s/versions?per_page=%d&sort=date",
		r.apiURL, url.PathEscape(name), historyPageSize)
	r.lastAPI = time.Now()
	body, err := r.get(rawURL)
	if err != nil {
		return nil, err
	}
	if body == nil {
		return nil, fmt.Errorf("GET %s: crate not found", rawURL)
	}
	var page struct {
		Versions []publishedVersion `json:"versions"`
	}
	if err := json.Unmarshal(body, &page); err != nil {
		return nil, fmt.Errorf("%s: malformed API response: %w", rawURL, err)
	}
	return page.Versions, nil
}
