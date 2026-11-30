package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// testdata/ holds real crates.io responses recorded 2026-11-28: sparse-index
// files verbatim, API version lists reduced to the fields the tool reads.
// bytesize 2.6.0 (2026-07-31) was trusted-published; 2.7.0 (2026-08-02) was
// published with a token.

type fakeCratesIO struct {
	*httptest.Server
	apiHits   atomic.Int32
	throttle  atomic.Int32 // answer this many requests with HTTP 429 first
	indexHits atomic.Int32
	mu        sync.Mutex
	agents    map[string]bool
}

func newFakeCratesIO(t *testing.T) *fakeCratesIO {
	t.Helper()
	f := &fakeCratesIO{agents: map[string]bool{}}
	f.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.agents[r.UserAgent()] = true
		f.mu.Unlock()
		if f.throttle.Add(-1) >= 0 {
			w.WriteHeader(http.StatusTooManyRequests)
			return
		}
		var file string
		if name, ok := strings.CutPrefix(r.URL.Path, "/api/v1/crates/"); ok {
			f.apiHits.Add(1)
			file = filepath.Join("testdata", "api", strings.TrimSuffix(name, "/versions")+".json")
		} else {
			f.indexHits.Add(1)
			file = filepath.Join("testdata", "index", filepath.FromSlash(r.URL.Path))
		}
		body, err := os.ReadFile(file)
		if err != nil {
			http.NotFound(w, r)
			return
		}
		w.Write(body)
	}))
	t.Cleanup(f.Close)
	return f
}

func (f *fakeCratesIO) registry() *httpRegistry {
	r := newHTTPRegistry(f.URL, f.URL)
	r.apiInterval = 0
	r.retryBase = time.Millisecond
	return r
}

func writeTree(t *testing.T, files map[string]string) string {
	t.Helper()
	root := t.TempDir()
	for rel, content := range files {
		p := filepath.Join(root, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return root
}

const crates = `source = "registry+https://github.com/rust-lang/crates.io-index"`

func lock(pkgs ...string) string {
	return "version = 4\n\n" + strings.Join(pkgs, "\n")
}

// Checksums of the recorded versions, as testdata/index lists them.
var recordedSums = map[string]string{
	"cfg-if@1.0.0":   "baf1de4339761588bc0619e3cbc0120ee582ebb74b53b4efbf79117bd2da40fd",
	"bytesize@2.6.0": "351a3e803ee3c6eaeee6b00076b767514b37c32a73d326c3ec7abddb7d6c3493",
	"bytesize@2.7.0": "7354288c522e7e980fafd2075d63d1285794c3a6a16cdd492f189ea406e5f18b",
}

const metadataSum = "[metadata]\n\"checksum cfg-if 1.0.0 (registry+https://github.com/rust-lang/crates.io-index)\" = " +
	"\"baf1de4339761588bc0619e3cbc0120ee582ebb74b53b4efbf79117bd2da40fd\"\n"

const zeroSum = "0000000000000000000000000000000000000000000000000000000000000000"

// pkg writes a lock entry; a recorded crates.io version gets its real checksum.
func pkg(name, version, sourceLine string) string {
	sum := ""
	if sourceLine == crates {
		sum = recordedSums[name+"@"+version]
	}
	return pkgSum(name, version, sourceLine, sum)
}

func pkgSum(name, version, sourceLine, sum string) string {
	s := "[[package]]\nname = \"" + name + "\"\nversion = \"" + version + "\"\n"
	if sourceLine != "" {
		s += sourceLine + "\n"
	}
	if sum != "" {
		s += "checksum = \"" + sum + "\"\n"
	}
	return s
}

func at(s string) time.Time {
	tm, err := time.Parse(time.RFC3339, s)
	if err != nil {
		panic(err)
	}
	return tm
}

func checkTree(t *testing.T, f *fakeCratesIO, now string, files map[string]string) ([]finding, error) {
	t.Helper()
	root := writeTree(t, files)
	pol, err := loadPolicy(root)
	if err != nil {
		return nil, err
	}
	c := checker{reg: f.registry(), pol: pol, now: at(now), log: &bytes.Buffer{}, maxLookups: maxAPILookups}
	return c.check(root)
}

func ids(fs []finding) string {
	var out []string
	for _, f := range fs {
		out = append(out, f.ruleID)
	}
	sort.Strings(out)
	return strings.Join(out, ",")
}

func TestChecks(t *testing.T) {
	const gitDep = `source = "git+https://github.com/example/forked?rev=abc123#abc123def"`
	cases := []struct {
		name    string
		now     string
		lock    string
		config  string
		want    string
		apiHits int32
	}{
		{name: "old crates.io versions and a workspace member are clean",
			now:  "2026-11-28T00:00:00Z",
			lock: lock(pkg("my-app", "0.1.0", ""), pkg("cfg-if", "1.0.0", crates), pkg("bytesize", "2.7.0", crates))},
		{name: "git source", now: "2026-11-28T00:00:00Z",
			lock: lock(pkg("forked", "0.3.0", gitDep)), want: "CLC001"},
		{name: "alternate registry", now: "2026-11-28T00:00:00Z",
			lock: lock(pkg("internal", "1.0.0", `source = "sparse+https://cargo.example.com/index/"`)), want: "CLC001"},
		{name: "allowlisted git source", now: "2026-11-28T00:00:00Z",
			lock:   lock(pkg("forked", "0.3.0", gitDep)),
			config: `{"allowed-sources": ["git+https://github.com/example/forked"]}`},
		{name: "allowlist is per repository", now: "2026-11-28T00:00:00Z",
			lock:   lock(pkg("forked", "0.3.0", gitDep)),
			config: `{"allowed-sources": ["git+https://github.com/example/other"]}`, want: "CLC001"},
		{name: "exemption does not cover a foreign source", now: "2026-11-28T00:00:00Z",
			lock:   lock(pkg("forked", "0.3.0", gitDep)),
			config: `{"exemptions": [{"package": "forked@0.3.0", "justification": "x"}]}`, want: "CLC001"},
		{name: "hours-old trusted-published version", now: "2026-07-31T23:59:59Z",
			lock: lock(pkg("bytesize", "2.6.0", crates)), apiHits: 1},
		{name: "recent token publish after trusted ones", now: "2026-08-09T03:27:39Z",
			lock: lock(pkg("cfg-if", "1.0.0", crates), pkg("bytesize", "2.7.0", crates)),
			want: "CLC003", apiHits: 1},
		{name: "one second inside the 30-day window", now: "2026-09-01T03:27:38Z",
			lock: lock(pkg("bytesize", "2.7.0", crates)), want: "CLC003", apiHits: 1},
		{name: "30 days old is not looked up", now: "2026-09-01T03:27:39Z",
			lock: lock(pkg("bytesize", "2.7.0", crates))},
		{name: "recent trusted-published version", now: "2026-08-09T03:27:39Z",
			lock: lock(pkg("bytesize", "2.6.0", crates)), apiHits: 1},
		{name: "exemption silences the regression without an API call", now: "2026-08-05T00:00:00Z",
			lock:   lock(pkg("bytesize", "2.7.0", crates)),
			config: `{"exemptions": [{"package": "bytesize@2.7.0", "justification": "fixes RUSTSEC-0000-0000"}]}`},
		{name: "exemption is per version", now: "2026-08-05T00:00:00Z",
			lock:   lock(pkg("bytesize", "2.7.0", crates)),
			config: `{"exemptions": [{"package": "bytesize@2.6.0", "justification": "x"}]}`,
			want:   "CLC003", apiHits: 1},
		{name: "checksum differs from the index", now: "2026-11-28T00:00:00Z",
			lock: lock(pkgSum("cfg-if", "1.0.0", crates, zeroSum)), want: "CLC007"},
		{name: "crates.io entry without a checksum", now: "2026-11-28T00:00:00Z",
			lock: lock(pkgSum("cfg-if", "1.0.0", crates, "")), want: "CLC007"},
		{name: "checksum mismatch is not exemptable", now: "2026-11-28T00:00:00Z",
			lock:   lock(pkgSum("cfg-if", "1.0.0", crates, zeroSum)),
			config: `{"exemptions": [{"package": "cfg-if@1.0.0", "justification": "x"}]}`, want: "CLC007"},
		{name: "correct checksums plus a stray [metadata] checksum key", now: "2026-11-28T00:00:00Z",
			lock: lock(pkg("cfg-if", "1.0.0", crates)) + "\n[metadata]\n" +
				"\"checksum other 9.9.9 (registry+https://github.com/rust-lang/crates.io-index)\" = \"" + zeroSum + "\"\n",
			want: "CLC007"},
		{name: "checksum only under [metadata], with a version marker", now: "2026-11-28T00:00:00Z",
			lock: lock(pkgSum("cfg-if", "1.0.0", crates, "")) + "\n" + metadataSum,
			want: "CLC007"},
		{name: "format-1 lockfile is reported once, not per package", now: "2026-11-28T00:00:00Z",
			lock: pkgSum("cfg-if", "1.0.0", crates, "") + "\n" + metadataSum,
			want: "CLC007"},
		{name: "[metadata] without checksum keys is ignored", now: "2026-11-28T00:00:00Z",
			lock: lock(pkg("cfg-if", "1.0.0", crates)) + "\n[metadata]\nnote = \"x\"\n"},
		{name: "version absent from the index", now: "2026-08-05T00:00:00Z",
			lock: lock(pkg("bytesize", "99.0.0", crates)), want: "CLC006"},
		{name: "crate absent from the index", now: "2026-08-05T00:00:00Z",
			lock: lock(pkg("no-such-crate-recorded", "1.0.0", crates)), want: "CLC006"},
		{name: "absent version, exempted", now: "2026-08-05T00:00:00Z",
			lock:   lock(pkg("bytesize", "99.0.0", crates)),
			config: `{"exemptions": [{"package": "bytesize@99.0.0", "justification": "private fork, vendored"}]}`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			f := newFakeCratesIO(t)
			files := map[string]string{"Cargo.lock": tc.lock}
			if tc.config != "" {
				files[configRelPath] = tc.config
			}
			got, err := checkTree(t, f, tc.now, files)
			if err != nil {
				t.Fatal(err)
			}
			if ids(got) != tc.want {
				t.Errorf("rules = %q, want %q (%v)", ids(got), tc.want, got)
			}
			if f.apiHits.Load() != tc.apiHits {
				t.Errorf("API requests = %d, want %d", f.apiHits.Load(), tc.apiHits)
			}
		})
	}
}

func TestEveryLockfileIsChecked(t *testing.T) {
	f := newFakeCratesIO(t)
	git := pkg("forked", "0.3.0", `source = "git+https://github.com/example/forked#abc"`)
	got, err := checkTree(t, f, "2026-11-28T00:00:00Z", map[string]string{
		"Cargo.lock":             lock(pkg("cfg-if", "1.0.0", crates)),
		"fuzz/Cargo.lock":        lock(pkg("cfg-if", "1.0.0", crates), git),
		"target/pkg/Cargo.lock":  lock(git),
		"vendor/dep/Cargo.lock":  lock(git),
		"crates/a/NotCargo.lock": lock(git),
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].uri != "fuzz/Cargo.lock" || got[0].line != 9 {
		t.Errorf("want one finding at fuzz/Cargo.lock:9, got %+v", got)
	}
	if f.indexHits.Load() != 1 {
		t.Errorf("index requests = %d, want 1 (one per distinct crate)", f.indexHits.Load())
	}
}

func TestManifestWithoutLockfile(t *testing.T) {
	f := newFakeCratesIO(t)
	manifest := "[package]\nname = \"lib\"\nversion = \"0.1.0\"\n"
	got, err := checkTree(t, f, "2026-11-28T00:00:00Z", map[string]string{
		"crates/lib/Cargo.toml": manifest, "Cargo.toml": "[workspace]\n", "target/Cargo.lock": lock(),
	})
	if err != nil || len(got) != 1 || got[0].ruleID != "CLC004" || got[0].uri != "Cargo.toml" {
		t.Errorf("manifest without lockfile: findings = %+v, err = %v", got, err)
	}
	got, err = checkTree(t, f, "2026-11-28T00:00:00Z", map[string]string{"README.md": "no Rust here\n"})
	if err != nil || len(got) != 0 {
		t.Errorf("no Rust: findings = %+v, err = %v", got, err)
	}
	got, err = checkTree(t, f, "2026-11-28T00:00:00Z", map[string]string{
		"Cargo.toml": manifest, "Cargo.lock": lock(pkg("lib", "0.1.0", "")),
	})
	if err != nil || len(got) != 0 {
		t.Errorf("manifest with lockfile: findings = %+v, err = %v", got, err)
	}
}

// stubRegistry serves crates c000.. published one hour apart, c000 newest.
type stubRegistry struct {
	now     time.Time
	history []string
}

func (s *stubRegistry) published(name string) time.Time {
	var n int
	fmt.Sscanf(name, "c%d", &n)
	return s.now.Add(-time.Duration(n+1) * time.Hour)
}

func (s *stubRegistry) indexVersions(names map[string]bool) (map[string]map[string]indexVersion, error) {
	out := map[string]map[string]indexVersion{}
	for name := range names {
		out[name] = map[string]indexVersion{"1.0.0": {published: s.published(name), cksum: zeroSum}}
	}
	return out, nil
}

func (s *stubRegistry) publishHistory(name string) ([]publishedVersion, error) {
	s.history = append(s.history, name)
	return []publishedVersion{{Num: "1.0.0", CreatedAt: s.published(name)}}, nil
}

func TestLookupBudget(t *testing.T) {
	var pkgs []string
	for i := 0; i < 5; i++ {
		pkgs = append(pkgs, pkgSum(fmt.Sprintf("c%03d", i), "1.0.0", crates, zeroSum))
	}
	root := writeTree(t, map[string]string{"Cargo.lock": lock(pkgs...)})
	for _, tc := range []struct{ budget, notes int }{{5, 0}, {3, 1}} {
		reg := &stubRegistry{now: at("2026-11-28T00:00:00Z")}
		var log bytes.Buffer
		c := checker{reg: reg, pol: policy{}, now: reg.now, log: &log, maxLookups: tc.budget}
		out := filepath.Join(t.TempDir(), "out.sarif")
		if err := c.scan(root, out); err != nil {
			t.Fatalf("budget %d: %v", tc.budget, err)
		}
		if len(reg.history) != tc.budget || reg.history[0] != "c000" {
			t.Errorf("budget %d: looked up %v, want the %d newest", tc.budget, reg.history, tc.budget)
		}
		// Skipped lookups are reported, but never as a result that fails the scan.
		var doc struct {
			Runs []struct {
				Results     []json.RawMessage `json:"results"`
				Invocations []struct {
					Notifications []json.RawMessage `json:"toolExecutionNotifications"`
				} `json:"invocations"`
			} `json:"runs"`
		}
		raw, err := os.ReadFile(out)
		if err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(raw, &doc); err != nil {
			t.Fatal(err)
		}
		notes := 0
		for _, inv := range doc.Runs[0].Invocations {
			notes += len(inv.Notifications)
		}
		if len(doc.Runs[0].Results) != 0 || notes != tc.notes {
			t.Errorf("budget %d: %d results, %d notifications, want 0 and %d", tc.budget, len(doc.Runs[0].Results), notes, tc.notes)
		}
		if said := strings.Contains(log.String(), "did not check the other 2"); said != (tc.notes == 1) {
			t.Errorf("budget %d: log %q", tc.budget, log.String())
		}
	}
}

// A version the index lists without a publish time is noted, not flagged.
func TestListedVersionWithoutPubtime(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/api/") {
			t.Errorf("unexpected API request %s", r.URL.Path)
		}
		w.Write([]byte(`{"name":"undated","vers":"1.0.0","cksum":"` + zeroSum + `","yanked":false}` + "\n"))
	}))
	defer srv.Close()
	root := writeTree(t, map[string]string{"Cargo.lock": lock(pkgSum("undated", "1.0.0", crates, zeroSum))})
	var log bytes.Buffer
	c := checker{reg: newHTTPRegistry(srv.URL, srv.URL), pol: policy{}, now: at("2026-11-28T00:00:00Z"), log: &log, maxLookups: maxAPILookups}
	got, err := c.check(root)
	if err != nil || len(got) != 0 {
		t.Fatalf("findings = %+v, err = %v", got, err)
	}
	if len(c.notes) != 1 || !strings.Contains(c.notes[0], "undated@1.0.0") {
		t.Errorf("notes = %q, want one naming undated@1.0.0", c.notes)
	}
}

func TestIndexFailureStopsEarly(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.WriteHeader(http.StatusForbidden)
	}))
	defer srv.Close()
	names := map[string]bool{}
	for i := 0; i < 400; i++ {
		names[fmt.Sprintf("c%03d", i)] = true
	}
	if _, err := newHTTPRegistry(srv.URL, srv.URL).indexVersions(names); err == nil {
		t.Fatal("want an error")
	}
	if n := hits.Load(); n > 4*indexWorkers {
		t.Errorf("%d requests after the first failure, want at most %d", n, 4*indexWorkers)
	}
}

func TestBadInputFailsClosed(t *testing.T) {
	good := lock(pkg("cfg-if", "1.0.0", crates))
	cases := map[string]map[string]string{
		"malformed lockfile":         {"Cargo.lock": "[[package]\nname ="},
		"package without a version":  {"Cargo.lock": "[[package]]\nname = \"x\"\n"},
		"crate name unsafe in a URL": {"Cargo.lock": lock(pkg("../../x", "1.0.0", crates))},
		"malformed config":           {"Cargo.lock": good, configRelPath: `{`},
		"unknown config key":         {"Cargo.lock": good, configRelPath: `{"min-age": 3}`},
		"exemption without reason":   {"Cargo.lock": good, configRelPath: `{"exemptions": [{"package": "a@1.0.0", "justification": " "}]}`},
		"exemption without version":  {"Cargo.lock": good, configRelPath: `{"exemptions": [{"package": "a", "justification": "x"}]}`},
		"allowed source with a rev":  {"Cargo.lock": good, configRelPath: `{"allowed-sources": ["git+https://h/r?rev=1"]}`},
	}
	for name, files := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := checkTree(t, newFakeCratesIO(t), "2026-11-28T00:00:00Z", files); err == nil {
				t.Error("want an error, got none")
			}
		})
	}
}

func TestRegistryFailuresFailClosed(t *testing.T) {
	var status atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(int(status.Load()))
	}))
	defer srv.Close()
	reg := newHTTPRegistry(srv.URL, srv.URL)
	reg.apiInterval, reg.retryBase = 0, time.Millisecond

	for _, code := range []int{http.StatusInternalServerError, http.StatusTooManyRequests, http.StatusForbidden} {
		status.Store(int32(code))
		if _, err := reg.indexVersions(map[string]bool{"cfg-if": true}); err == nil {
			t.Errorf("index HTTP %d: want an error", code)
		}
		if _, err := reg.publishHistory("cfg-if"); err == nil {
			t.Errorf("API HTTP %d: want an error", code)
		}
	}
	// The index says "not published" with a 404; the API has no such answer.
	status.Store(http.StatusNotFound)
	if _, err := reg.publishHistory("cfg-if"); err == nil {
		t.Error("API 404: want an error")
	}
}

func TestThrottledRequestIsRetried(t *testing.T) {
	f := newFakeCratesIO(t)
	f.throttle.Store(1)
	history, err := f.registry().publishHistory("bytesize")
	if err != nil || len(history) == 0 {
		t.Fatalf("history = %d versions, err = %v", len(history), err)
	}
}

func TestAPIRequestsAreSpacedAndIdentified(t *testing.T) {
	f := newFakeCratesIO(t)
	reg := f.registry()
	reg.apiInterval = 60 * time.Millisecond
	start := time.Now()
	for i := 0; i < 3; i++ {
		if _, err := reg.publishHistory("bytesize"); err != nil {
			t.Fatal(err)
		}
	}
	if elapsed := time.Since(start); elapsed < 2*reg.apiInterval {
		t.Errorf("3 API requests took %v, want at least %v", elapsed, 2*reg.apiInterval)
	}
	if len(f.agents) != 1 || !f.agents["wrangle-cargo-lock-check (https://github.com/TomHennen/wrangle)"] {
		t.Errorf("User-Agent headers seen: %v, want only %q", f.agents, userAgent)
	}
}

func TestVersionMissingFromHistoryIsAnError(t *testing.T) {
	history := []publishedVersion{{Num: "1.0.0", CreatedAt: at("2026-01-01T00:00:00Z")}}
	if _, err := tokenAfterTrusted(history, "2.0.0"); err == nil {
		t.Error("want an error for a version the API did not return")
	}
}

func TestIndexPath(t *testing.T) {
	for name, want := range map[string]string{
		"a": "1/a", "cc": "2/cc", "syn": "3/s/syn", "serde": "se/rd/serde", "Inflector": "in/fl/inflector",
	} {
		if got := indexPath(name); got != want {
			t.Errorf("indexPath(%q) = %q, want %q", name, got, want)
		}
	}
}

func TestRunWritesSARIF(t *testing.T) {
	f := newFakeCratesIO(t)
	root := writeTree(t, map[string]string{"sub/Cargo.lock": lock(
		pkg("cfg-if", "1.0.0", crates),
		pkg("forked", "0.3.0", `source = "git+https://github.com/example/forked#abc"`))})
	out := filepath.Join(t.TempDir(), "output.sarif")
	var stderr bytes.Buffer
	if code := run([]string{"cargo-lock-check", "-index-url", f.URL, "-api-url", f.URL, root, out}, &stderr); code != 0 {
		t.Fatalf("exit %d: %s", code, stderr.String())
	}
	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Version string
		Runs    []struct {
			Results []struct {
				RuleID    string `json:"ruleId"`
				Level     string
				Locations []struct {
					PhysicalLocation struct {
						ArtifactLocation struct{ URI string }
						Region           struct{ StartLine int }
					}
				}
			}
		}
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	if doc.Version != "2.1.0" || len(doc.Runs) != 1 || len(doc.Runs[0].Results) != 1 {
		t.Fatalf("unexpected SARIF: %s", raw)
	}
	r := doc.Runs[0].Results[0]
	loc := r.Locations[0].PhysicalLocation
	if r.RuleID != "CLC001" || r.Level != "error" || loc.ArtifactLocation.URI != "sub/Cargo.lock" || loc.Region.StartLine != 9 {
		t.Errorf("unexpected result: %+v", r)
	}
}

func TestRunExitsTwoOnError(t *testing.T) {
	root := writeTree(t, map[string]string{"Cargo.lock": "not toml ["})
	var stderr bytes.Buffer
	if code := run([]string{"cargo-lock-check", root, filepath.Join(t.TempDir(), "o.sarif")}, &stderr); code != 2 {
		t.Errorf("exit %d, want 2", code)
	}
	if code := run([]string{"cargo-lock-check", root}, &stderr); code != 2 {
		t.Errorf("usage error: exit %d, want 2", code)
	}
}
