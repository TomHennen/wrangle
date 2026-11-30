// Command cargo-lock-check audits every Cargo.lock under a source tree against
// the crates.io registry. See SPEC.md for the rules and configuration.
//
// Usage: cargo-lock-check [-index-url URL] [-api-url URL] <src_dir> <out_sarif>
// Exit: 0 SARIF written (with or without findings), 2 tool error (fail closed).
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/BurntSushi/toml"
	"github.com/owenrumney/go-sarif/v3/pkg/report"
	"github.com/owenrumney/go-sarif/v3/pkg/report/v210/sarif"
)

const (
	cratesIOSource = "registry+https://github.com/rust-lang/crates.io-index"
	configRelPath  = ".wrangle/cargo-lock-check.json"
	// Versions published longer ago than this are not checked for a publishing
	// regression: each check costs a rate-limited crates.io API request.
	regressionWindow = 30 * 24 * time.Hour
	// At one request per second this keeps the run well inside the adapter timeout.
	maxAPILookups = 120
	day           = 24 * time.Hour
)

var skipDirs = map[string]bool{".git": true, "target": true, "vendor": true, "node_modules": true}

type ruleMeta struct {
	level, severity, desc string
}

var rules = map[string]ruleMeta{
	"CLC001": {"error", "8.0", "Locked package comes from a source other than crates.io"},
	"CLC003": {"warning", "5.0", "Locked version was token-published after trusted-published versions"},
	"CLC004": {"warning", "4.0", "Cargo manifest without any Cargo.lock: nothing was checked"},
	"CLC006": {"warning", "6.0", "Locked crates.io version is not in the crates.io index"},
	"CLC007": {"error", "9.0", "Lockfile checksum is missing or differs from the crates.io index"},
}

type finding struct {
	ruleID  string
	uri     string
	line    int
	message string
}

type exemption struct {
	Package       string `json:"package"`
	Justification string `json:"justification"`
}

type config struct {
	AllowedSources []string    `json:"allowed-sources"`
	Exemptions     []exemption `json:"exemptions"`
}

type policy struct {
	sources map[string]bool
	exempt  map[string]bool
}

var exemptionRe = regexp.MustCompile(`^[A-Za-z0-9_-]+@[0-9A-Za-z.+-]+$`)

// loadPolicy reads the optional config file; absent means defaults.
func loadPolicy(srcDir string) (policy, error) {
	p := policy{sources: map[string]bool{}, exempt: map[string]bool{}}
	raw, err := os.ReadFile(filepath.Join(srcDir, filepath.FromSlash(configRelPath)))
	if errors.Is(err, fs.ErrNotExist) {
		return p, nil
	}
	if err != nil {
		return p, err
	}
	var c config
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c); err != nil {
		return p, fmt.Errorf("%s: %w", configRelPath, err)
	}
	if dec.More() {
		return p, fmt.Errorf("%s: trailing data after the JSON object", configRelPath)
	}
	for _, s := range c.AllowedSources {
		if s == "" || s != sourceKey(s) {
			return p, fmt.Errorf("%s: allowed-sources entry %q must be a source without `?query` or `#fragment`", configRelPath, s)
		}
		p.sources[s] = true
	}
	for _, e := range c.Exemptions {
		if !exemptionRe.MatchString(e.Package) {
			return p, fmt.Errorf("%s: exemption package %q must be name@version", configRelPath, e.Package)
		}
		if strings.TrimSpace(e.Justification) == "" {
			return p, fmt.Errorf("%s: exemption for %s needs a justification", configRelPath, e.Package)
		}
		p.exempt[e.Package] = true
	}
	return p, nil
}

// sourceKey drops the per-revision suffix of a lockfile source
// (`git+https://host/repo?rev=x#sha` -> `git+https://host/repo`).
func sourceKey(source string) string {
	if i := strings.IndexAny(source, "?#"); i >= 0 {
		return source[:i]
	}
	return source
}

type lockPackage struct {
	Name     string `toml:"name"`
	Version  string `toml:"version"`
	Source   string `toml:"source"`
	Checksum string `toml:"checksum"`
	line     int
}

var packageHeaderRe = regexp.MustCompile(`^\s*\[\[package\]\]\s*(#.*)?$`)

// parseLock also reports whether `[metadata]` holds checksum keys, which make
// Cargo discard every checksum in a lockfile of format 2 or later.
func parseLock(path string) ([]lockPackage, bool, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, false, err
	}
	var doc struct {
		Package  []lockPackage  `toml:"package"`
		Metadata map[string]any `toml:"metadata"`
	}
	if err := toml.Unmarshal(raw, &doc); err != nil {
		return nil, false, fmt.Errorf("%s: %w", path, err)
	}
	metadataSums := false
	for key := range doc.Metadata {
		metadataSums = metadataSums || strings.HasPrefix(key, "checksum ")
	}
	// The decoder keeps no positions; the Nth header line is the Nth package.
	var lines []int
	for i, l := range strings.Split(string(raw), "\n") {
		if packageHeaderRe.MatchString(l) {
			lines = append(lines, i+1)
		}
	}
	for i := range doc.Package {
		doc.Package[i].line = 1
		if len(lines) == len(doc.Package) {
			doc.Package[i].line = lines[i]
		}
		if doc.Package[i].Name == "" || doc.Package[i].Version == "" {
			return nil, false, fmt.Errorf("%s: package entry %d has no name or version", path, i+1)
		}
	}
	return doc.Package, metadataSums, nil
}

// findLocks returns src-relative slash paths of every Cargo.lock, and of the
// shallowest Cargo.toml ("" when there is none).
func findLocks(srcDir string) ([]string, string, error) {
	var out []string
	manifest := ""
	err := filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if path != srcDir && skipDirs[d.Name()] {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Name() != "Cargo.lock" && d.Name() != "Cargo.toml" {
			return nil
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil {
			return err
		}
		rel = filepath.ToSlash(rel)
		switch {
		case d.Name() == "Cargo.lock":
			out = append(out, rel)
		case manifest == "" || strings.Count(rel, "/") < strings.Count(manifest, "/"):
			manifest = rel
		}
		return nil
	})
	sort.Strings(out)
	return out, manifest, err
}

type checker struct {
	reg registry
	pol policy
	now time.Time
	log io.Writer
	// maxLookups caps publish-history requests per run.
	maxLookups int
	// notes says what the run left unchecked; they are not findings.
	notes []string
}

func plural(n int) string {
	if n == 1 {
		return ""
	}
	return "s"
}

func (c *checker) check(srcDir string) ([]finding, error) {
	locks, manifest, err := findLocks(srcDir)
	if err != nil {
		return nil, err
	}
	if len(locks) == 0 && manifest != "" {
		return []finding{{"CLC004", manifest, 1, "This repository has a Cargo manifest but no " +
			"Cargo.lock, so no dependency was checked. Commit Cargo.lock (`cargo generate-lockfile`) " +
			"so the locked versions can be checked."}}, nil
	}
	type located struct {
		uri string
		pkg lockPackage
	}
	metadataSums := map[string]bool{}
	var registryPkgs []located
	var findings []finding
	names := map[string]bool{}
	for _, uri := range locks {
		pkgs, stale, err := parseLock(filepath.Join(srcDir, filepath.FromSlash(uri)))
		if err != nil {
			return nil, err
		}
		if stale {
			metadataSums[uri] = true
			findings = append(findings, finding{"CLC007", uri, 1, "This lockfile has `checksum` " +
				"keys under `[metadata]`, the form Cargo wrote before lockfile format 2. Cargo " +
				"discards every checksum in a current-format lockfile that has one and accepts " +
				"what the configured source serves, so they are not checked here. Regenerate " +
				"the lockfile with a current Cargo against crates.io."})
		}
		for _, p := range pkgs {
			switch {
			case p.Source == "":
			case p.Source == cratesIOSource:
				if !crateNameRe.MatchString(p.Name) {
					return nil, fmt.Errorf("%s: invalid crate name %q", uri, p.Name)
				}
				registryPkgs = append(registryPkgs, located{uri, p})
				names[p.Name] = true
			case !c.pol.sources[sourceKey(p.Source)]:
				findings = append(findings, finding{"CLC001", uri, p.line, fmt.Sprintf(
					"%s %s is locked to `%s`, not crates.io. Such a source bypasses crates.io's "+
						"malware removal and has no registry checksum or publishing record. Depend on a "+
						"crates.io release, or add \"%s\" to `allowed-sources` in %s.",
					p.Name, p.Version, p.Source, sourceKey(p.Source), configRelPath)})
			}
		}
	}
	fmt.Fprintf(c.log, "cargo-lock-check: %d lockfile%s, %d crates.io package%s, %d distinct crate%s\n",
		len(locks), plural(len(locks)), len(registryPkgs), plural(len(registryPkgs)), len(names), plural(len(names)))

	index, err := c.reg.indexVersions(names)
	if err != nil {
		return nil, err
	}

	// crate -> locked versions recent enough to need the publishing check.
	recent := map[string]map[string]bool{}
	newest := map[string]time.Time{}
	undated := map[string]bool{}
	for _, lp := range registryPkgs {
		p := lp.pkg
		id := p.Name + "@" + p.Version
		entry, ok := index[p.Name][p.Version]
		// Not exemptable: nothing legitimate changes a crates.io checksum.
		switch {
		case !ok:
		case p.Checksum == "" && metadataSums[lp.uri]:
		case p.Checksum == "":
			findings = append(findings, finding{"CLC007", lp.uri, p.line, fmt.Sprintf(
				"%s %s is locked to crates.io with no `checksum`, so Cargo would accept any "+
					"bytes for it. crates.io publishes %s for this version; regenerate the entry "+
					"with Cargo against crates.io.", p.Name, p.Version, entry.cksum)})
		case !strings.EqualFold(p.Checksum, entry.cksum):
			findings = append(findings, finding{"CLC007", lp.uri, p.line, fmt.Sprintf(
				"%s %s is locked with checksum %s, but crates.io publishes %s for this version. "+
					"The lockfile accepts bytes other than what crates.io serves, as happens when "+
					"it was resolved against a replaced source (`[source.crates-io] replace-with`) "+
					"or edited by hand. Regenerate the entry with Cargo against crates.io.",
				p.Name, p.Version, p.Checksum, entry.cksum)})
		}
		if c.pol.exempt[id] {
			fmt.Fprintf(c.log, "cargo-lock-check: %s exempted by %s\n", id, configRelPath)
			continue
		}
		pub := entry.published
		if !ok {
			findings = append(findings, finding{"CLC006", lp.uri, p.line, fmt.Sprintf(
				"%s %s is locked to crates.io but is not in the crates.io index: crates.io "+
					"deleted it (its response to malware) or never published it. Yanked versions "+
					"stay in the index, so this is not a yank. Lock a published version, or "+
					"exempt \"%s\" with a justification in %s.", p.Name, p.Version, id, configRelPath)})
			continue
		}
		if pub.IsZero() {
			undated[id] = true
			continue
		}
		if c.now.Sub(pub) < regressionWindow {
			if recent[p.Name] == nil {
				recent[p.Name] = map[string]bool{}
			}
			recent[p.Name][p.Version] = true
			if pub.After(newest[p.Name]) {
				newest[p.Name] = pub
			}
		}
	}

	if len(undated) > 0 {
		note := fmt.Sprintf("%d locked version%s listed in the crates.io index without a publish "+
			"time; the publishing check (CLC003) did not cover: %s.",
			len(undated), plural(len(undated)), strings.Join(sortedKeys(undated), ", "))
		c.notes = append(c.notes, note)
		fmt.Fprintf(c.log, "cargo-lock-check: %s\n", note)
	}
	fmt.Fprintf(c.log, "cargo-lock-check: %d crate%s with a version published in the last %d days\n",
		len(recent), plural(len(recent)), int(regressionWindow/day))
	// Over budget, the newest publishes are checked: they have had the least
	// time for a compromise to be noticed.
	lookups := sortedKeys(recent)
	sort.SliceStable(lookups, func(i, j int) bool { return newest[lookups[i]].After(newest[lookups[j]]) })
	if skipped := len(lookups) - c.maxLookups; skipped > 0 {
		lookups = lookups[:c.maxLookups]
		note := fmt.Sprintf("%d crates have a locked version published in the last %d days; the "+
			"publishing check (CLC003) covered the %d most recently published and did not check "+
			"the other %d, to stay within the crates.io API rate limit.",
			len(recent), int(regressionWindow/day), c.maxLookups, skipped)
		c.notes = append(c.notes, note)
		fmt.Fprintf(c.log, "cargo-lock-check: %s\n", note)
	}
	regressed := map[string]string{}
	for _, name := range lookups {
		history, err := c.reg.publishHistory(name)
		if err != nil {
			return nil, err
		}
		for version := range recent[name] {
			prior, err := tokenAfterTrusted(history, version)
			if err != nil {
				return nil, fmt.Errorf("%s: %w (exempt \"%s@%s\" in %s to skip it)",
					name, err, name, version, configRelPath)
			}
			if prior != "" {
				regressed[name+"@"+version] = prior
			}
		}
	}
	for _, lp := range registryPkgs {
		id := lp.pkg.Name + "@" + lp.pkg.Version
		if prior, ok := regressed[id]; ok {
			findings = append(findings, finding{"CLC003", lp.uri, lp.pkg.line, fmt.Sprintf(
				"%s %s was published with an API token, although the earlier %s was published "+
					"through Trusted Publishing. That is what a release made with a stolen token "+
					"looks like; confirm with the maintainers that the release is theirs, then "+
					"exempt \"%s\" with a justification in %s.",
				lp.pkg.Name, lp.pkg.Version, prior, id, configRelPath)})
		}
	}
	return findings, nil
}

// tokenAfterTrusted returns the newest earlier trusted-published version when
// `version` itself was token-published, else "".
func tokenAfterTrusted(history []publishedVersion, version string) (string, error) {
	var target *publishedVersion
	for i := range history {
		if history[i].Num == version {
			target = &history[i]
			break
		}
	}
	if target == nil {
		return "", fmt.Errorf("version %s is not among the %d most recently published versions in the crates.io API",
			version, len(history))
	}
	if target.trusted() {
		return "", nil
	}
	var prior *publishedVersion
	for i := range history {
		v := &history[i]
		if v.trusted() && v.CreatedAt.Before(target.CreatedAt) && (prior == nil || v.CreatedAt.After(prior.CreatedAt)) {
			prior = v
		}
	}
	if prior == nil {
		return "", nil
	}
	return prior.Num, nil
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func writeSARIF(findings []finding, notes []string, outPath string) error {
	rep := report.NewV210Report()
	run := sarif.NewRunWithInformationURI("cargo-lock-check", "https://github.com/TomHennen/wrangle")

	used := map[string]bool{}
	for _, f := range findings {
		used[f.ruleID] = true
	}
	for _, id := range sortedKeys(used) {
		m := rules[id]
		pb := sarif.NewPropertyBag()
		pb.Add("security-severity", m.severity)
		run.AddRule(id).
			WithShortDescription(sarif.NewMultiformatMessageString().WithText(m.desc)).
			WithDefaultConfiguration(sarif.NewReportingConfiguration().WithLevel(m.level)).
			WithProperties(pb)
	}
	for _, f := range findings {
		run.CreateResultForRule(f.ruleID).
			WithLevel(rules[f.ruleID].level).
			WithMessage(sarif.NewTextMessage(f.message)).
			AddLocation(sarif.NewLocationWithPhysicalLocation(
				sarif.NewPhysicalLocation().
					WithArtifactLocation(sarif.NewSimpleArtifactLocation(f.uri)).
					WithRegion(sarif.NewRegion().WithStartLine(f.line)),
			))
	}
	if len(notes) > 0 {
		var notifications []*sarif.Notification
		for _, note := range notes {
			notifications = append(notifications,
				sarif.NewNotification().WithLevel("note").WithMessage(sarif.NewTextMessage(note)))
		}
		run.AddInvocation(sarif.NewInvocation().WithExecutionSuccessful(true).
			WithToolExecutionNotifications(notifications))
	}
	rep.AddRun(run)
	return rep.WriteFile(outPath)
}

func run(args []string, stderr io.Writer) int {
	fs := flag.NewFlagSet("cargo-lock-check", flag.ContinueOnError)
	fs.SetOutput(stderr)
	indexURL := fs.String("index-url", defaultIndexURL, "crates.io sparse index base URL")
	apiURL := fs.String("api-url", defaultAPIURL, "crates.io API base URL")
	fs.Usage = func() {
		fmt.Fprintln(stderr, "Usage: cargo-lock-check [-index-url URL] [-api-url URL] <src_dir> <out_sarif>")
	}
	if err := fs.Parse(args[1:]); err != nil || fs.NArg() != 2 {
		fs.Usage()
		return 2
	}
	fail := func(err error) int {
		fmt.Fprintf(stderr, "cargo-lock-check: %v\ncargo-lock-check: failing closed.\n", err)
		return 2
	}
	pol, err := loadPolicy(fs.Arg(0))
	if err != nil {
		return fail(err)
	}
	c := checker{reg: newHTTPRegistry(*indexURL, *apiURL), pol: pol, now: time.Now(), log: stderr, maxLookups: maxAPILookups}
	if err := c.scan(fs.Arg(0), fs.Arg(1)); err != nil {
		return fail(err)
	}
	return 0
}

// scan checks srcDir and writes the SARIF report.
func (c *checker) scan(srcDir, outPath string) error {
	findings, err := c.check(srcDir)
	if err != nil {
		return err
	}
	sort.SliceStable(findings, func(i, j int) bool {
		a, b := findings[i], findings[j]
		if a.uri != b.uri {
			return a.uri < b.uri
		}
		if a.line != b.line {
			return a.line < b.line
		}
		return a.ruleID < b.ruleID
	})
	return writeSARIF(findings, c.notes, outPath)
}

func main() {
	os.Exit(run(os.Args, os.Stderr))
}
