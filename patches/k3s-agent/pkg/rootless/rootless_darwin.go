//go:build darwin

package rootless

import "errors"

func Rootless(stateDir string, enableIPv6 bool) error {
	return errors.New("rootless mode is a Linux feature; a darwin node already runs unprivileged")
}
