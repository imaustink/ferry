package main

import (
	"context"
	"testing"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

func withDisk(m *unstructured.Unstructured, disk string) *unstructured.Unstructured {
	_ = unstructured.SetNestedField(m.Object, disk, "spec", "disk")
	return m
}

// A disk's size is fixed when its VM boots, so a machine made before the class
// asked for another is replaced. Sizes compare as quantities, not strings.
func TestADiskSizeChangeIsDrift(t *testing.T) {
	p := providerWith("",
		withDisk(machineWith("small", ""), "8Gi"),
		withDisk(machineWith("same", ""), "32768Mi"),
		machineWith("unsized", ""))
	p.nodeClass.Spec.DiskGi = 32
	for name, want := range map[string]string{"small": "NodeClassDiskChanged", "same": "", "unsized": "NodeClassDiskChanged"} {
		got, err := p.IsDrifted(context.Background(), claimFor(name))
		if err != nil || string(got) != want {
			t.Errorf("%s: drift %q, %v; want %q", name, got, err, want)
		}
	}
	p.nodeClass.Spec.DiskGi = 0
	if got, _ := p.IsDrifted(context.Background(), claimFor("small")); got != "" {
		t.Errorf("drifted with no disk size asked for: %q", got)
	}
}

// Without ephemeral-storage in the catalogue, a pod that requests any fits no
// shape and Karpenter provisions nothing for it.
func TestShapesAdvertiseTheDisk(t *testing.T) {
	p := providerWith("")
	s := shape{cpus: 2, memoryGi: 4}
	if _, ok := p.capacity(s)[corev1.ResourceEphemeralStorage]; ok {
		t.Error("advertised ephemeral storage with no disk size known")
	}
	p.imageBytes = 8 * gibibyte
	if got := p.capacity(s)[corev1.ResourceEphemeralStorage]; got.Value() != 8*gibibyte {
		t.Errorf("image-sized disk advertised as %s", got.String())
	}
	p.nodeClass.Spec.DiskGi = 40
	if got := p.capacity(s)[corev1.ResourceEphemeralStorage]; got.Value() != 40*gibibyte {
		t.Errorf("40Gi disk advertised as %s", got.String())
	}
	types, err := p.GetInstanceTypes(context.Background(), nil)
	if err != nil || len(types) == 0 {
		t.Fatalf("instance types: %d, %v", len(types), err)
	}
	if got := types[0].Overhead.EvictionThreshold[corev1.ResourceEphemeralStorage]; got.Value() != 500*mebibyte {
		t.Errorf("eviction threshold %s, want the node's 500Mi", got.String())
	}
}

func TestDiskSizeComesFromTheEnvironment(t *testing.T) {
	t.Setenv("FERRY_MACHINE_DISK_GI", "64")
	if got := configFromEnv().nodeClass().Spec.DiskGi; got != 64 {
		t.Errorf("node class disk %d", got)
	}
}
