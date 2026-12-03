// Package ferry is a k3s executor for a ferry node: a Mac whose kubelet is
// ferry's darwin build, whose runtime is ferry-cri (one VM per pod), and whose
// pod network is ferry's switch speaking flannel VXLAN.
//
// k3s calls the kubelet, the runtime and the network through executor.Executor,
// and its own implementation (pkg/executor/embed) exists only for Linux and
// Windows. Everything else the agent does -- joining with the node token,
// node passwords, certificates from the supervisor, the API server tunnel and
// load balancer -- is k3s's own code, unchanged.
package ferry

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/k3s-io/k3s/pkg/agent/cri"
	"github.com/k3s-io/k3s/pkg/cli/cmds"
	daemonconfig "github.com/k3s-io/k3s/pkg/daemons/config"
	"github.com/k3s-io/k3s/pkg/daemons/executor"
	"github.com/k3s-io/k3s/pkg/signals"
	"github.com/k3s-io/k3s/pkg/util"
	"github.com/sirupsen/logrus"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apiserver/pkg/authentication/authenticator"
	"k8s.io/client-go/kubernetes"
)

var errNotANode = fmt.Errorf("a ferry node runs only the k3s agent: %w", os.ErrInvalid)

const (
	annotationPrefix = "flannel.alpha.coreos.com/"
	backendVXLAN     = "vxlan"
)

type Ferry struct {
	// The darwin kubelet to run.
	KubeletPath string
	// Where the other nodes' "cidr vtep-mac ip" routes go, for ferry-cri.
	RoutesFile string
	// Where this node's pod CIDR goes once k3s has assigned it.
	PodCIDRFile string
	// Where the cluster's network goes before the runtime is waited for:
	// the cluster and Service CIDRs, and the pod CIDR this node expects.
	// ferry-cri is started from it.
	NetworkFile string
	// Where the kubelet's pid goes. macOS has no parent-death signal, so a
	// kubelet whose agent was stopped would otherwise run on as an orphan;
	// this is how 'ferry down' finds it.
	KubeletPIDFile string
	// The VTEP MAC this node advertises to flannel.
	VTEPMAC string
	VNI     int

	nodeConfig     *daemonconfig.Node
	apiServerReady <-chan struct{}
	etcdReady      chan struct{}
	criReady       chan struct{}
}

// FromEnvironment reads the settings ferry passes the agent.
func FromEnvironment() (*Ferry, error) {
	f := &Ferry{
		KubeletPath:    os.Getenv("FERRY_KUBELET"),
		RoutesFile:     os.Getenv("FERRY_FLANNEL_ROUTES"),
		PodCIDRFile:    os.Getenv("FERRY_POD_CIDR_FILE"),
		NetworkFile:    os.Getenv("FERRY_K3S_NETWORK_FILE"),
		KubeletPIDFile: os.Getenv("FERRY_KUBELET_PIDFILE"),
		VTEPMAC:        os.Getenv("FERRY_FLANNEL_VTEP_MAC"),
		VNI:            1,
	}
	if f.VTEPMAC == "" {
		f.VTEPMAC = "0e:fe:44:00:00:01"
	}
	return f, nil
}

func (f *Ferry) Bootstrap(ctx context.Context, nodeConfig *daemonconfig.Node, cfg cmds.Agent) error {
	f.nodeConfig = nodeConfig
	f.apiServerReady = util.APIServerReadyChan(ctx, nodeConfig.AgentConfig.KubeConfigK3sController, util.DefaultAPIServerReadyTimeout)
	f.etcdReady = make(chan struct{})
	f.criReady = make(chan struct{})
	return nil
}

// Kubelet runs ferry's kubelet as a child process with the arguments k3s
// built. ferry's own settings ride in a drop-in beside k3s's in --config-dir.
func (f *Ferry) Kubelet(ctx context.Context, args []string) error {
	if f.KubeletPath == "" {
		return fmt.Errorf("FERRY_KUBELET is not set: the agent needs ferry's darwin kubelet")
	}
	go func() {
		<-f.APIServerReadyChan()
		logrus.Infof("ferry: running %s %s", f.KubeletPath, strings.Join(args, " "))
		cmd := exec.CommandContext(ctx, f.KubeletPath, args...)
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		// SIGTERM rather than exec's default SIGKILL, so the kubelet can
		// stop cleanly when the agent does.
		cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
		cmd.WaitDelay = 10 * time.Second
		if err := cmd.Start(); err != nil {
			signals.RequestShutdown(fmt.Errorf("start kubelet: %w", err))
			return
		}
		if f.KubeletPIDFile != "" {
			_ = writeAtomic(f.KubeletPIDFile, fmt.Sprintf("%d\n", cmd.Process.Pid))
		}
		err := cmd.Wait()
		if err != nil && ctx.Err() == nil {
			signals.RequestShutdown(fmt.Errorf("kubelet exited: %w", err))
		}
		signals.RequestShutdown(nil)
	}()
	return nil
}

// KubeProxy does nothing: Service rules for a ferry node are rendered by
// ferry-proxyd and applied inside each pod's VM, and ferry starts it.
func (f *Ferry) KubeProxy(ctx context.Context, args []string) error {
	logrus.Infof("ferry: kube-proxy is ferry-proxyd's job on this node")
	return nil
}

// CRI waits for ferry-cri. Before it does, it publishes the network
// ferry-cri has to start on, which only the agent knows: the cluster and
// Service CIDRs come from the server's config, and this node's pod CIDR from
// the Node list.
//
// The pod CIDR is a prediction. The node controller assigns it after the
// kubelet registers, the kubelet starts only once the runtime is up, and the
// runtime's network is the pod CIDR. A node that already exists keeps the CIDR
// it has, which is certain. A new one is predicted to get the lowest /24 no
// node holds, which is what the range allocator does until a node has been
// deleted and its candidate has moved on. When the prediction is wrong, the
// node still gets a CIDR of its own, and ferry restarts on that one.
func (f *Ferry) CRI(ctx context.Context, cfg *daemonconfig.Node) error {
	if f.NetworkFile != "" {
		if err := f.publishNetwork(ctx, cfg); err != nil {
			return err
		}
	}
	return executor.CloseIfNilErr(cri.WaitForService(ctx, cfg.ContainerRuntimeEndpoint, "CRI"), f.criReady)
}

var errUnsupportedNetwork = errors.New("unsupported network")

func (f *Ferry) publishNetwork(ctx context.Context, cfg *daemonconfig.Node) error {
	cluster, service := cfg.AgentConfig.ClusterCIDR, cfg.AgentConfig.ServiceCIDR
	// ferry-cri numbers a node's /24 by the third octet of a /16, which is
	// also k3s's default (10.42.0.0/16, a /24 per node).
	if cluster == nil || cluster.IP.To4() == nil {
		return fmt.Errorf("a ferry node needs an IPv4 cluster CIDR; this cluster's is %v", cluster)
	}
	if ones, _ := cluster.Mask.Size(); ones != 16 {
		return fmt.Errorf("a ferry node needs a /16 cluster CIDR, k3s's default; this cluster's is %s", cluster)
	}
	if service == nil {
		return fmt.Errorf("the server did not say its Service CIDR")
	}
	client, err := util.GetClientSet(cfg.AgentConfig.KubeConfigKubelet)
	if err != nil {
		return err
	}
	var pod, serverVersion string
	for {
		// The server's version too, which ferry picks this node's agent and
		// kubelet by. Nothing has registered yet, so switching them now
		// leaves no trace in the cluster.
		var v interface{ String() string }
		if v, err = client.Discovery().ServerVersion(); err == nil {
			serverVersion = v.String()
			pod, err = predictPodCIDR(ctx, client, cfg.AgentConfig.NodeName, cluster)
		}
		if err == nil {
			break
		}
		if errors.Is(err, errUnsupportedNetwork) {
			return err
		}
		logrus.Infof("ferry: waiting to read the cluster's nodes: %v", err)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(2 * time.Second):
		}
	}
	logrus.Infof("ferry: server %s, cluster %s, services %s, this node expects %s", serverVersion, cluster, service, pod)
	return writeAtomic(f.NetworkFile, fmt.Sprintf("server-version %s\ncluster-cidr %s\nservice-cidr %s\npod-cidr %s\n",
		serverVersion, cluster, service, pod))
}

// predictPodCIDR is the node's own pod CIDR when it has one, and otherwise the
// lowest /24 of the cluster CIDR no node holds.
func predictPodCIDR(ctx context.Context, client kubernetes.Interface, name string, cluster *net.IPNet) (string, error) {
	nodes, err := client.CoreV1().Nodes().List(ctx, metav1.ListOptions{})
	if err != nil {
		return "", err
	}
	base := cluster.IP.To4()
	used := map[byte]bool{}
	for _, n := range nodes.Items {
		for _, c := range append([]string{n.Spec.PodCIDR}, n.Spec.PodCIDRs...) {
			_, ipn, err := net.ParseCIDR(c)
			if err != nil || ipn.IP.To4() == nil || !cluster.Contains(ipn.IP) {
				continue
			}
			if ones, _ := ipn.Mask.Size(); ones != 24 {
				return "", fmt.Errorf("%w: node %s has pod CIDR %s, and a ferry node needs a /24 per node", errUnsupportedNetwork, n.Name, c)
			}
			if n.Name == name {
				return ipn.String(), nil
			}
			used[ipn.IP.To4()[2]] = true
		}
	}
	for i := 0; i < 256; i++ {
		if !used[byte(i)] {
			return fmt.Sprintf("%d.%d.%d.0/24", base[0], base[1], i), nil
		}
	}
	return "", fmt.Errorf("%w: no /24 of %s is free", errUnsupportedNetwork, cluster)
}

func (f *Ferry) Containerd(ctx context.Context, cfg *daemonconfig.Node) error {
	return fmt.Errorf("embedded containerd is not available on a ferry node; pass --container-runtime-endpoint")
}

func (f *Ferry) Docker(ctx context.Context, cfg *daemonconfig.Node) error {
	return fmt.Errorf("docker is not available on a ferry node")
}

// CNI puts the node on flannel. ferry-cri's switch carries the frames; this
// is the control half flannel would otherwise do: advertise this node's VTEP
// on its Node, and keep the other nodes' routes where ferry-cri reads them.
func (f *Ferry) CNI(ctx context.Context, wg *sync.WaitGroup, cfg *daemonconfig.Node) error {
	if cfg.Flannel.Backend != backendVXLAN {
		return fmt.Errorf("flannel backend %q: a ferry node can join only a vxlan cluster", cfg.Flannel.Backend)
	}
	client, err := util.GetClientSet(cfg.AgentConfig.KubeConfigKubelet)
	if err != nil {
		return err
	}
	name := cfg.AgentConfig.NodeName
	ip := cfg.AgentConfig.NodeIP

	podCIDR, err := waitForPodCIDR(ctx, client, name)
	if err != nil {
		return err
	}
	logrus.Infof("ferry: node %s has pod CIDR %s", name, podCIDR)
	if f.PodCIDRFile != "" {
		if err := writeAtomic(f.PodCIDRFile, podCIDR+"\n"); err != nil {
			return err
		}
	}

	data, _ := json.Marshal(map[string]any{"VNI": f.VNI, "VtepMAC": f.VTEPMAC})
	patch, _ := json.Marshal(map[string]any{"metadata": map[string]any{"annotations": map[string]string{
		annotationPrefix + "backend-type":        backendVXLAN,
		annotationPrefix + "backend-data":        string(data),
		annotationPrefix + "kube-subnet-manager": "true",
		annotationPrefix + "public-ip":           ip,
	}}})
	if _, err := client.CoreV1().Nodes().Patch(ctx, name, types.MergePatchType, patch, metav1.PatchOptions{}); err != nil {
		return fmt.Errorf("advertise this node to flannel: %w", err)
	}
	logrus.Infof("ferry: advertised to flannel: vtep %s at %s", f.VTEPMAC, ip)

	wg.Add(1)
	go func() {
		defer wg.Done()
		f.keepRoutes(ctx, client, name)
	}()
	return nil
}

func waitForPodCIDR(ctx context.Context, client kubernetes.Interface, name string) (string, error) {
	for {
		node, err := client.CoreV1().Nodes().Get(ctx, name, metav1.GetOptions{})
		if err == nil && node.Spec.PodCIDR != "" {
			return node.Spec.PodCIDR, nil
		}
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(2 * time.Second):
		}
	}
}

// keepRoutes polls rather than watches: nodes join and leave rarely, and a
// node that recreates flannel.1 with a new MAC is picked up within seconds.
func (f *Ferry) keepRoutes(ctx context.Context, client kubernetes.Interface, self string) {
	last := ""
	for {
		if nodes, err := client.CoreV1().Nodes().List(ctx, metav1.ListOptions{}); err == nil {
			var lines []string
			for _, n := range nodes.Items {
				a := n.Annotations
				if n.Name == self || a[annotationPrefix+"backend-type"] != backendVXLAN || n.Spec.PodCIDR == "" {
					continue
				}
				var d struct{ VtepMAC string }
				if json.Unmarshal([]byte(a[annotationPrefix+"backend-data"]), &d) != nil || d.VtepMAC == "" {
					continue
				}
				lines = append(lines, fmt.Sprintf("%s %s %s", n.Spec.PodCIDR, d.VtepMAC, a[annotationPrefix+"public-ip"]))
			}
			sort.Strings(lines)
			text := strings.Join(lines, "\n") + "\n"
			if text != last && f.RoutesFile != "" {
				if err := writeAtomic(f.RoutesFile, text); err == nil {
					last = text
					logrus.Infof("ferry: flannel routes: %s", strings.Join(lines, "; "))
				}
			}
		} else {
			logrus.Warnf("ferry: list nodes for flannel routes: %v", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(5 * time.Second):
		}
	}
}

func writeAtomic(path, text string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(text), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func (f *Ferry) APIServerReadyChan() <-chan struct{} { return f.apiServerReady }
func (f *Ferry) ETCDReadyChan() <-chan struct{}      { return f.etcdReady }
func (f *Ferry) CRIReadyChan() <-chan struct{}       { return f.criReady }
func (f *Ferry) IsSelfHosted() bool                  { return false }

// The server half of the interface. A ferry node is never a k3s server.
func (f *Ferry) APIServerHandlers(ctx context.Context) (authenticator.Request, http.Handler, error) {
	return nil, nil, errNotANode
}
func (f *Ferry) APIServer(ctx context.Context, args []string) error { return errNotANode }
func (f *Ferry) Scheduler(ctx context.Context, nodeReady <-chan struct{}, args []string) error {
	return errNotANode
}
func (f *Ferry) ControllerManager(ctx context.Context, args []string) error { return errNotANode }
func (f *Ferry) CurrentETCDOptions() (executor.InitialOptions, error) {
	return executor.InitialOptions{}, errNotANode
}
func (f *Ferry) ETCD(ctx context.Context, wg *sync.WaitGroup, args *executor.ETCDConfig, extraArgs []string, test executor.TestFunc) error {
	return errNotANode
}
func (f *Ferry) CloudControllerManager(ctx context.Context, ccmRBACReady <-chan struct{}, args []string) error {
	return errNotANode
}
