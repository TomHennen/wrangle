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

var (
	cratesTokenEnvRe = regexp.MustCompile(`^CARGO_REGISTRY_TOKEN$|^CARGO_REGISTRIES_[A-Z0-9_]+_TOKEN$`)
	shellSeparators  = regexp.MustCompile("&&|\\|\\||[;|&\n(`]")
	shellComment     = regexp.MustCompile(`(^|\s)#.*`)
	envAssignment    = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*=`)
	commandPrefix    = map[string]bool{
		"sudo": true, "exec": true, "time": true, "env": true, "command": true, "nohup": true,
		"if": true, "then": true, "else": true, "elif": true, "while": true, "until": true,
		"do": true, "!": true, "{": true,
	}
	shells = map[string]bool{"bash": true, "sh": true, "zsh": true, "dash": true}
	// Subcommands that never build or run dependency code.
	quietCargo = map[string]bool{
		"login": true, "logout": true, "owner": true, "yank": true, "fmt": true, "metadata": true,
		"tree": true, "fetch": true, "generate-lockfile": true, "locate-project": true,
		"pkgid": true, "help": true, "version": true,
	}
)

func hasTokenEnv(env *yaml.Node) bool {
	env = resolve(env)
	if env == nil || env.Kind != yaml.MappingNode {
		return false
	}
	for i := 0; i+1 < len(env.Content); i += 2 {
		if cratesTokenEnvRe.MatchString(env.Content[i].Value) {
			return true
		}
	}
	return false
}

func dropFlags(words []string) []string {
	for len(words) > 0 && strings.HasPrefix(words[0], "-") {
		words = words[1:]
	}
	return words
}

// commandWords strips what may precede the command proper: keywords, env
// assignments, a `case` pattern, `sh -c "`, `rustup run <toolchain>`.
func commandWords(words []string) []string {
	for len(words) > 0 {
		w := words[0]
		switch {
		case commandPrefix[w] || envAssignment.MatchString(w) || strings.HasSuffix(w, ")"):
			words = words[1:]
		case shells[w]:
			if words = dropFlags(words[1:]); len(words) > 0 {
				words[0] = strings.TrimLeft(words[0], `"'`)
			}
		case w == "rustup" && len(words) > 1 && words[1] == "run":
			if words = dropFlags(words[2:]); len(words) > 0 {
				words = words[1:]
			}
		default:
			return words
		}
	}
	return nil
}

// cargoCommands returns the arguments of every cargo invocation in a script.
func cargoCommands(script string) [][]string {
	script = strings.ReplaceAll(script, "\\\n", " ")
	var out [][]string
	for _, line := range strings.Split(script, "\n") {
		for _, command := range shellSeparators.Split(shellComment.ReplaceAllString(line, ""), -1) {
			words := commandWords(strings.Fields(command))
			if len(words) == 0 || (words[0] != "cargo" && !strings.HasSuffix(words[0], "/cargo")) {
				continue
			}
			args := []string{}
			for _, w := range words[1:] {
				if w = strings.TrimRight(w, ")`\"'"); w != "" {
					args = append(args, w)
				}
			}
			out = append(out, args)
		}
	}
	return out
}

func cargoSubcommand(args []string) string {
	for _, arg := range args {
		if !strings.HasPrefix(arg, "+") && !strings.HasPrefix(arg, "-") {
			return arg
		}
	}
	return ""
}

func hasFlag(args []string, flag string) bool {
	for _, arg := range args {
		if arg == flag || strings.HasPrefix(arg, flag+"=") {
			return true
		}
	}
	return false
}

// usesCratesToken reports whether a script logs in to or publishes to a registry.
func usesCratesToken(script string) bool {
	for _, args := range cargoCommands(script) {
		sub := cargoSubcommand(args)
		if sub == "login" || hasFlag(args, "--token") || (sub == "publish" && !hasFlag(args, "--dry-run")) {
			return true
		}
	}
	return false
}

// holdsCratesToken reports whether a job has a crates.io publish token.
func holdsCratesToken(workflowEnv, job *yaml.Node) bool {
	if hasTokenEnv(workflowEnv) || hasTokenEnv(mapGet(job, "env")) || anyScalarContains(job, cratesTokenSecret) {
		return true
	}
	for _, step := range seq(mapGet(job, "steps")) {
		step = resolve(step)
		if usesAction(step, "rust-lang/crates-io-auth-action") || hasTokenEnv(mapGet(step, "env")) {
			return true
		}
		if run := mapGet(step, "run"); run != nil && usesCratesToken(run.Value) {
			return true
		}
	}
	return false
}

// cargoCompiles returns the first cargo command in a script that may build or
// run dependency code, or "".
func cargoCompiles(script string) string {
	for _, args := range cargoCommands(script) {
		sub := cargoSubcommand(args)
		switch {
		case sub == "" || quietCargo[sub]:
		case sub == "publish" || sub == "package":
			if !hasFlag(args, "--no-verify") {
				return "cargo " + sub + "` without `--no-verify"
			}
		default:
			return "cargo " + sub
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
			if !holdsCratesToken(mapGet(w.root, "env"), job) {
				continue
			}
			for _, step := range seq(mapGet(job, "steps")) {
				step = resolve(step)
				var what string
				if run := mapGet(step, "run"); run != nil {
					if cmd := cargoCompiles(run.Value); cmd != "" {
						what = "runs `" + cmd + "`, which can execute dependencies' build scripts and proc macros"
					}
				}
				if cache := restoresCargoCache(step); cache != "" {
					what = "restores a Cargo cache with " + cache + ", whose contents Cargo trusts without checking"
				}
				if what == "" {
					continue
				}
				findings = append(findings, finding{"WL008", w.uri, w.abspath, step.Line, fmt.Sprintf(
					"Job '%s' holds a crates.io token and also %s, so a compromised dependency "+
						"or cache can steal the token or alter what is published. Compile and test in "+
						"a job without the token, and publish with `cargo publish --no-verify` and no cache.",
					id, what)})
			}
		}
	}
	return findings
}
