// Package buildinfo holds metadata injected at build time via -ldflags.
//
//	go build -ldflags "-X github.com/johirulalam/devops-task/internal/buildinfo.Version=1.2.3"
package buildinfo

import "runtime"

// These are overridden by the linker; the defaults identify a local dev build.
var (
	Version = "dev"
	Commit  = "unknown"
	Date    = "unknown"
)

// GoVersion is the Go toolchain the binary was compiled with.
func GoVersion() string { return runtime.Version() }
