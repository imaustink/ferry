// ferry-karpenter provisions machines for pods that have nowhere to run, and
// takes them away again when they are empty.
//
// It is Karpenter, used as a library, with ferry as its cloud provider. What it
// adds to mode 2 is the thing that makes mode 2 usable as a default: nobody
// declares a Machine or chooses its size. A pod that does not fit causes a node
// shaped to fit it, and an idle node gives its memory back to the Mac.
//
// It runs as a native macOS process beside ferry-machined and the control
// plane, not as a pod in the cluster it provisions for. docs/MACHINES.md
// expected the opposite and listed "Karpenter runs as a pod" as an argument
// against using it -- but Karpenter v1 is a library with no webhooks, and ferry
// already runs its controllers natively. Out of cluster removes the bootstrap
// problem entirely: there is no chicken and egg where the thing that makes
// nodes needs a node to run on, and no Linux image to build and publish for it.
//
// The command line belongs to Karpenter. Its operator parses os.Args with its
// own flag set and refuses to start on an argument it does not recognise, so
// ferry's settings arrive through the environment -- see config.go -- and
// anything passed here is Karpenter's own.
package main

import (
	"log"
	"os"

	"k8s.io/utils/clock"

	"sigs.k8s.io/karpenter/pkg/controllers"
	"sigs.k8s.io/karpenter/pkg/controllers/nodeoverlay"
	"sigs.k8s.io/karpenter/pkg/controllers/state"
	"sigs.k8s.io/karpenter/pkg/events"
	"sigs.k8s.io/karpenter/pkg/operator"

	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/tools/clientcmd"
)

func main() {
	log.SetFlags(log.Ltime)

	kubeconfig := os.Getenv("KUBECONFIG")
	if kubeconfig == "" {
		log.Fatal("KUBECONFIG must point at the cluster to provision for")
	}
	cfg, err := clientcmd.BuildConfigFromFlags("", kubeconfig)
	if err != nil {
		log.Fatalf("kubeconfig: %v", err)
	}
	dyn, err := dynamic.NewForConfig(cfg)
	if err != nil {
		log.Fatalf("dynamic client: %v", err)
	}

	// Built here rather than read from the cluster. It describes the Mac --
	// what it will spend, and what shapes it will boot -- and ferry already
	// knows those from the process that started this. A cluster object would be
	// a second place for them to disagree.
	conf := configFromEnv()
	nodeClass := conf.nodeClass()
	provider := NewProvider(dyn, nodeClass)

	shapes := nodeClass.bounds().shapes()
	log.Printf("==> ferry-karpenter")
	log.Printf("    budget   %d cpus and %d GiB across all machines",
		conf.bounds.limitCPUs, conf.bounds.limitMemoryGi)
	log.Printf("    machines %d-%d cpus, %d-%d GiB",
		conf.bounds.minCPUs, conf.bounds.maxCPUs, conf.bounds.minMemoryGi, conf.bounds.maxMemoryGi)
	// Guarded rather than indexed. An empty catalogue is a configuration a
	// Mac reaches without doing anything strange -- FERRY_MACHINE_MAX_MEMORY_GI
	// is a quarter of the host's memory, so an 8 GiB Mac with
	// FERRY_MACHINE_MIN_MEMORY_GI=4 admits no shape at all. The NodeClass
	// controller already reports that as a NodeClass that is not Ready, which
	// says what is wrong; a panic here would kill the process before it could.
	if len(shapes) == 0 {
		log.Printf("    shapes   none; these cpu and memory ranges admit no machine")
	} else {
		log.Printf("    shapes   %d offered, %s to %s",
			len(shapes), shapes[0].name(), shapes[len(shapes)-1].name())
	}

	// NewOperator reads the cluster from controller-runtime's ambient config,
	// which out of cluster is KUBECONFIG -- already set, since it is how this
	// process was told where to connect.
	ctx, op := operator.NewOperator()
	mgr := op.Manager
	// The Mac's own node and pods, read from the manager's cache, so machines
	// are not made from memory the Mac's pod VMs hold. See host in shapes.go.
	provider.kube = mgr.GetClient()
	provider.hostNode = os.Getenv("FERRY_HOST_NODE")
	if info, err := os.Stat(machineImage(nodeClass, os.Getenv("FERRY_NODE_DISK"))); err == nil {
		provider.imageBytes = info.Size()
	}
	if d := provider.diskBytes(); d > 0 {
		log.Printf("    disk     %d GiB per machine", d/gibibyte)
	} else {
		log.Printf("    disk     the node image's size, not known here; no ephemeral storage advertised")
	}
	if provider.hostNode == "" {
		log.Printf("    host     FERRY_HOST_NODE unset; machines are bounded by the budget alone")
	}
	recorder := events.NewRecorder(mgr.GetEventRecorderFor("ferry-karpenter"))
	cluster := state.NewCluster(clock.RealClock{}, mgr.GetClient(), provider)
	store := nodeoverlay.NewInstanceTypeStore()

	// Karpenter's own controllers, plus the one that says whether this Mac can
	// make the machines the NodeClass describes. Without that last one the
	// NodePool never becomes ready and the provisioner runs happily, forever,
	// provisioning nothing.
	all := controllers.NewControllers(
		ctx, mgr, clock.RealClock{}, mgr.GetClient(), recorder,
		provider, provider, cluster, store,
	)
	all = append(all, &nodeClassController{
		kube:     mgr.GetClient(),
		bounds:   conf.bounds,
		nodeDisk: os.Getenv("FERRY_NODE_DISK"),
	})

	op.WithControllers(ctx, all...).Start(ctx)
}
