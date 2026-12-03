package ferry

import (
	"context"
	"errors"
	"net"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

func node(name, cidr string) *corev1.Node {
	n := &corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: name}}
	if cidr != "" {
		n.Spec.PodCIDR, n.Spec.PodCIDRs = cidr, []string{cidr}
	}
	return n
}

func TestPredictPodCIDR(t *testing.T) {
	_, cluster, _ := net.ParseCIDR("10.42.0.0/16")
	for _, tc := range []struct {
		name  string
		nodes []*corev1.Node
		want  string
		bad   bool
	}{
		{name: "the second node of a fresh cluster", nodes: []*corev1.Node{node("server", "10.42.0.0/24")}, want: "10.42.1.0/24"},
		{name: "a gap left by a deleted node", nodes: []*corev1.Node{node("server", "10.42.0.0/24"), node("b", "10.42.2.0/24")}, want: "10.42.1.0/24"},
		{name: "a rejoin keeps its own", nodes: []*corev1.Node{node("server", "10.42.0.0/24"), node("mac", "10.42.7.0/24")}, want: "10.42.7.0/24"},
		{name: "registered, not yet assigned", nodes: []*corev1.Node{node("server", "10.42.0.0/24"), node("mac", "")}, want: "10.42.1.0/24"},
		{name: "a CIDR outside the cluster is ignored", nodes: []*corev1.Node{node("server", "10.99.0.0/24")}, want: "10.42.0.0/24"},
		{name: "not a /24 per node", nodes: []*corev1.Node{node("server", "10.42.0.0/25")}, bad: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			client := fake.NewSimpleClientset()
			for _, n := range tc.nodes {
				if _, err := client.CoreV1().Nodes().Create(context.Background(), n, metav1.CreateOptions{}); err != nil {
					t.Fatal(err)
				}
			}
			got, err := predictPodCIDR(context.Background(), client, "mac", cluster)
			if tc.bad {
				if !errors.Is(err, errUnsupportedNetwork) {
					t.Fatalf("got %q, %v; want errUnsupportedNetwork", got, err)
				}
				return
			}
			if err != nil || got != tc.want {
				t.Fatalf("got %q, %v; want %q", got, err, tc.want)
			}
		})
	}
}
