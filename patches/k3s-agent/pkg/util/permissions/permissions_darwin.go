//go:build darwin

package permissions

// IsPrivileged is nil on darwin: ferry's node runs as the logged-in user by
// design (vmnet and Virtualization.framework need no root), and nothing the
// agent does there needs it.
func IsPrivileged() error { return nil }
