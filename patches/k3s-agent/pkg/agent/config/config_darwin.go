//go:build darwin

package config

import (
	"github.com/k3s-io/k3s/pkg/cli/cmds"
	"github.com/k3s-io/k3s/pkg/daemons/config"
)

// ferry: a darwin node never runs containerd or cri-dockerd. Its runtime is
// ferry-cri, given with --container-runtime-endpoint.
func applyContainerdOSSpecificConfig(nodeConfig *config.Node) error { return nil }

func applyContainerdQoSClassConfigFileIfPresent(envInfo *cmds.Agent, containerdConfig *config.Containerd) error {
	return nil
}

func applyCRIDockerdOSSpecificConfig(nodeConfig *config.Node) error { return nil }

// Files are written 0600 by the user the agent runs as, which on a Mac is the
// logged-in user, not root.
func configureACL(file string) error { return nil }
