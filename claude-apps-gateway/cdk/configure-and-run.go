// configure-and-run renders the one gateway setting that must remain mutable
// after the image is built: the model allow-list managed by the admin console.
// All secrets are still expanded by the gateway itself at boot.
package main

import (
	"fmt"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
)

const (
	templatePath = "/etc/claude/gateway.yaml.template"
	configPath   = "/tmp/gateway.yaml"
	marker       = "__AVAILABLE_MODELS__"
)

var validModelID = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,127}$`)

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "gateway-config: "+format+"\n", args...)
	os.Exit(1)
}

func parseList(name string) []string {
	values, err := parseRawList(os.Getenv(name))
	if err != nil {
		fail("%s %v", name, err)
	}
	return values
}

func parseRawList(input string) ([]string, error) {
	raw := strings.TrimSpace(input)
	raw = strings.TrimPrefix(raw, "[")
	raw = strings.TrimSuffix(raw, "]")
	if strings.TrimSpace(raw) == "" {
		return nil, nil
	}

	seen := map[string]bool{}
	var values []string
	for _, item := range strings.Split(raw, ",") {
		value := strings.Trim(strings.TrimSpace(item), `"'`)
		if !validModelID.MatchString(value) {
			return nil, fmt.Errorf("contains an invalid model ID %q", value)
		}
		if !seen[value] {
			seen[value] = true
			values = append(values, value)
		}
	}
	return values, nil
}

func main() {
	selected := parseList("AVAILABLE_MODELS_RAW")
	allowed := parseList("ALLOWED_MODELS_RAW")
	if len(selected) == 0 {
		fail("AVAILABLE_MODELS_RAW must contain at least one model")
	}
	if len(allowed) == 0 {
		fail("ALLOWED_MODELS_RAW must contain the curated deployment catalog")
	}

	allowedSet := map[string]bool{}
	for _, id := range allowed {
		allowedSet[id] = true
	}
	for _, id := range selected {
		if !allowedSet[id] {
			sort.Strings(allowed)
			fail("model %q is outside the curated catalog %v", id, allowed)
		}
	}

	template, err := os.ReadFile(templatePath)
	if err != nil {
		fail("read template: %v", err)
	}
	if strings.Count(string(template), marker) != 1 {
		fail("template must contain exactly one %s marker", marker)
	}

	quoted := make([]string, 0, len(selected))
	for _, id := range selected {
		quoted = append(quoted, strconv.Quote(id))
	}
	rendered := strings.Replace(string(template), marker, "["+strings.Join(quoted, ", ")+"]", 1)
	if err := os.WriteFile(configPath, []byte(rendered), 0o600); err != nil {
		fail("write rendered config: %v", err)
	}

	claude := "/usr/local/bin/claude"
	if err := syscall.Exec(claude, []string{claude, "gateway", "--config", configPath}, os.Environ()); err != nil {
		fail("start gateway: %v", err)
	}
}
