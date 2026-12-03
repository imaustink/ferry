//go:build darwin

package cmds

const (
	// ferry: unused, since a darwin node brings its own runtime.
	DefaultSnapshotter = "native"
)
