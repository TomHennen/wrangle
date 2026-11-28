package main

import (
	"fmt"
	"regexp"
	"strings"

	"gopkg.in/yaml.v3"
)

const (
	cratesTokenEnv    = "CARGO_REGISTRY_TOKEN"
	cratesTokenSecret = "secrets." + cratesTokenEnv
)

func usesAction(step *yaml.Node, action string) bool {
	u := mapGet(step, "uses")
	return u != nil && u.Kind == yaml.ScalarNode &&
		strings.HasPrefix(strings.ToLower(strings.TrimSpace(u.Value)), action+"@")
}

func anyScalarContains(n *yaml.Node, needle string) bool {
	n = resolve(n)
	if n == nil {
		return false
	}
	if n.Kind == yaml.ScalarNode {
		return strings.Contains(n.Value, needle)
	}
	for _, c := range n.Content {
		if anyScalarContains(c, needle) {
			return true
		}
	}
	return false
}

func seq(n *yaml.Node) []*yaml.Node {
	if n == nil || n.Kind != yaml.SequenceNode {
		return nil
	}
	return n.Content
}

// mintsCratesToken reports whether a job obtains a crates.io publish token.
func mintsCratesToken(workflowEnv, job *yaml.Node) bool {
	if mapGet(workflowEnv, cratesTokenEnv) != nil || mapGet(mapGet(job, "env"), cratesTokenEnv) != nil ||
		anyScalarContains(job, cratesTokenSecret) {
		return true
	}
	for _, step := range seq(mapGet(job, "steps")) {
		if usesAction(step, "rust-lang/crates-io-auth-action") ||
			mapGet(mapGet(step, "env"), cratesTokenEnv) != nil {
			return true
		}
	}
	return false
}

var (
	shellSeparators = regexp.MustCompile(`&&|\|\||[;|\n]`)
	shellComment    = regexp.MustCompile(`(^|\s)#.*`)
	envAssignment   = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*=`)
	commandPrefix   = map[string]bool{"sudo": true, "exec": true, "time": true, "env": true}
	compilingCargo  = map[string]bool{
		"build": true, "b": true, "test": true, "t": true, "check": true, "c": true, "clippy": true,
	}
)

// cargoCompiles returns the first cargo command in a script that compiles the
// dependency graph, or "".
func cargoCompiles(script string) string {
	script = strings.ReplaceAll(script, "\\\n", " ")
	var commands []string
	for _, line := range strings.Split(script, "\n") {
		commands = append(commands, shellSeparators.Split(shellComment.ReplaceAllString(line, ""), -1)...)
	}
	for _, command := range commands {
		words := strings.Fields(command)
		for len(words) > 0 && (commandPrefix[words[0]] || envAssignment.MatchString(words[0])) {
			words = words[1:]
		}
		if len(words) == 0 || (words[0] != "cargo" && !strings.HasSuffix(words[0], "/cargo")) {
			continue
		}
		var sub string
		for _, arg := range words[1:] {
			if strings.HasPrefix(arg, "+") || strings.HasPrefix(arg, "-") || arg == "auditable" {
				continue
			}
			sub = arg
			break
		}
		if compilingCargo[sub] {
			return "cargo " + sub
		}
		if sub == "publish" && !strings.Contains(" "+strings.Join(words, " ")+" ", " --no-verify ") {
			return "cargo publish"
		}
	}
	return ""
}

// restoresCargoCache names the cache a step restores, or "".
func restoresCargoCache(step *yaml.Node) string {
	with := mapGet(step, "with")
	switch {
	case usesAction(step, "swatinem/rust-cache"):
		return "Swatinem/rust-cache"
	case usesAction(step, "mozilla-actions/sccache-action"):
		return "mozilla-actions/sccache-action"
	case usesAction(step, "actions-rust-lang/setup-rust-toolchain"):
		if c := mapGet(with, "cache"); c == nil || strings.TrimSpace(c.Value) != "false" {
			return "actions-rust-lang/setup-rust-toolchain (set `cache: false`)"
		}
	case usesAction(step, "actions/cache"), usesAction(step, "actions/cache/restore"):
		if p := mapGet(with, "path"); p != nil {
			path := strings.ToLower(p.Value)
			if strings.Contains(path, "cargo") || strings.Contains(path, "target") {
				return "actions/cache"
			}
		}
	}
	return ""
}

// checkPublishJobs flags jobs that mix a crates.io token with dependency code.
func checkPublishJobs(workflows []workflowDoc) []finding {
	var findings []finding
	for _, w := range workflows {
		jobs := mapGet(w.root, "jobs")
		if jobs == nil || jobs.Kind != yaml.MappingNode {
			continue
		}
		for i := 0; i+1 < len(jobs.Content); i += 2 {
			id, job := jobs.Content[i].Value, resolve(jobs.Content[i+1])
			if !mintsCratesToken(mapGet(w.root, "env"), job) {
				continue
			}
			for _, step := range seq(mapGet(job, "steps")) {
				step = resolve(step)
				var what string
				if run := mapGet(step, "run"); run != nil {
					if cmd := cargoCompiles(run.Value); cmd != "" {
						what = "runs `" + cmd + "`, which executes every dependency's build scripts and proc macros"
					}
				}
				if cache := restoresCargoCache(step); cache != "" {
					what = "restores a Cargo cache with " + cache + ", whose contents Cargo trusts without checking"
				}
				if what == "" {
					continue
				}
				findings = append(findings, finding{"WL008", w.uri, w.abspath, step.Line, fmt.Sprintf(
					"Job '%s' obtains a crates.io token and also %s, so a compromised dependency "+
						"or cache can steal the token or alter what is published. Compile and test in "+
						"a job without the token, and publish with `cargo publish --no-verify` and no cache.",
					id, what)})
			}
		}
	}
	return findings
}
