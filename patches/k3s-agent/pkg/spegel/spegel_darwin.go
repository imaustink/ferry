//go:build darwin

// ferry: k3s's embedded registry mirror (Spegel) shares images out of each
// node's containerd with the others, peer to peer. A ferry node runs no
// containerd, and k3s already refuses the mirror on any agent with an external
// runtime ("embedded registry mirror requires embedded containerd"). So darwin
// gets the shape the agent compiles against and none of the mirror: no libp2p,
// no containerd client, 18 MB less agent (118 MB to 100 MB).
package spegel

import (
	"context"
	"errors"

	"github.com/k3s-io/k3s/pkg/daemons/config"
)

// Bootstrapper stands in for Spegel's routing.Bootstrapper.
type Bootstrapper interface{}

// Config is generated from this k3s tag's own spegel.go by
// build-k3s-agent.sh (spegel_config_darwin.go), so its fields are the ones the
// agent of that release sets: they differ between minors.

var DefaultRegistry = &Config{}

func NewAgentBootstrapper(server, token, dataDir string) Bootstrapper { return nil }

var errNoMirror = errors.New("the embedded registry mirror needs containerd, which a ferry node does not run")

func (c *Config) Start(ctx context.Context, nodeConfig *config.Node, criReadyChan <-chan struct{}) error {
	return errNoMirror
}

// InjectMirror would point containerd at the mirror. There is no containerd.
func (c *Config) InjectMirror(nodeConfig *config.Node) {}
