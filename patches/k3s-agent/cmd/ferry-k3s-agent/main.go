// ferry-k3s-agent is k3s's agent for a ferry Mac: k3s's own join, tunnel,
// certificates and load balancer, with ferry's executor underneath.
package main

import (
	"context"
	"errors"
	"os"

	"github.com/k3s-io/k3s/pkg/cli/agent"
	"github.com/k3s-io/k3s/pkg/cli/cmds"
	"github.com/k3s-io/k3s/pkg/configfilearg"
	"github.com/k3s-io/k3s/pkg/daemons/executor"
	"github.com/k3s-io/k3s/pkg/executor/ferry"
	"github.com/sirupsen/logrus"
	"github.com/urfave/cli/v2"
)

func main() {
	f, err := ferry.FromEnvironment()
	if err != nil {
		logrus.Fatal(err)
	}
	executor.Set(f)

	app := cmds.NewApp()
	app.DisableSliceFlagSeparator = true
	app.Commands = []*cli.Command{
		cmds.NewAgentCommand(agent.Run),
	}
	if err := app.Run(configfilearg.MustParse(os.Args)); err != nil && !errors.Is(err, context.Canceled) {
		logrus.Fatalf("Error: %v", err)
	}
}
