package main

import (
	"runtime/debug"
	"testing"
)

// A version set with -ldflags -X wins; otherwise sstui names itself by the
// version Go stamped from git, so a plain go build in a tagged checkout, or
// a go install of a tag, doesn't print "dev".
func TestStampedVersion(t *testing.T) {
	info := func(v string) func() (*debug.BuildInfo, bool) {
		return func() (*debug.BuildInfo, bool) { return &debug.BuildInfo{Main: debug.Module{Version: v}}, true }
	}
	none := func() (*debug.BuildInfo, bool) { return nil, false }
	for _, tt := range []struct {
		name, ldflags string
		read          func() (*debug.BuildInfo, bool)
		want          string
	}{
		{"set with -ldflags", "v1.4.1", info("v9.9.9"), "v1.4.1"},
		{"tagged checkout", "dev", info("v1.4.2"), "v1.4.2"},
		{"between tags, uncommitted changes", "dev", info("v1.4.2-0.20261208120000-abcdef012345+dirty"), "v1.4.2-0.20261208120000-abcdef012345+dirty"},
		{"no git (a source tarball)", "dev", info("(devel)"), "dev"},
		{"nothing recorded", "dev", info(""), "dev"},
		{"no build info", "dev", none, "dev"},
	} {
		if got := stampedVersion(tt.ldflags, tt.read); got != tt.want {
			t.Errorf("%s: %q, want %q", tt.name, got, tt.want)
		}
	}
}
