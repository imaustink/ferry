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

// What ext4 keeps for itself, as mkfs.ext4 1.47 with init.sh's options measured
// it, has to be inside what the shapes hold back: a pod that fits the shape and
// not the node is given one machine after another.
func TestShapesHoldBackTheFilesystemsShare(t *testing.T) {
	p := providerWith("")
	if p.filesystemOverhead() != nil {
		t.Error("held back storage with no disk size known")
	}
	for gi, mib := range map[int64]int64{1: 50, 2: 102, 4: 144, 8: 228, 16: 429, 20: 493, 32: 818, 40: 946, 64: 1592, 128: 3140, 256: 5197, 512: 9324} {
		p.nodeClass.Spec.DiskGi = gi
		types, err := p.GetInstanceTypes(context.Background(), nil)
		if err != nil || len(types) == 0 {
			t.Fatalf("instance types: %d, %v", len(types), err)
		}
		got := types[0].Allocatable()[corev1.ResourceEphemeralStorage]
		if node := (gi*1024 - mib - 500) * mebibyte; got.Value() > node {
			t.Errorf("%dGi: shape offers %d bytes, the node %d", gi, got.Value(), node)
		}
	}
}

// With no data disk the storage is the node image's, whose ext4 is
// EXT4Unpacker's: 8455184384 bytes is what a node on the 8 GiB image reported.
func TestShapesHoldBackTheImagesShare(t *testing.T) {
	p := providerWith("")
	p.imageBytes = 8 * gibibyte
	types, err := p.GetInstanceTypes(context.Background(), nil)
	if err != nil || len(types) == 0 {
		t.Fatalf("instance types: %d, %v", len(types), err)
	}
	got := types[0].Allocatable()[corev1.ResourceEphemeralStorage]
	if node := int64(8455184384 - 500*mebibyte); got.Value() > node {
		t.Errorf("shape offers %d bytes, the node %d", got.Value(), node)
	}
}

func TestTheImageMachinesAreClonedFrom(t *testing.T) {
	n := &FerryNodeClass{}
	if got := machineImage(n, "/node.ext4"); got != "/node.ext4" {
		t.Errorf("no image named: %q", got)
	}
	n.Spec.Image = "/other.ext4"
	if got := machineImage(n, "/node.ext4"); got != "/other.ext4" {
		t.Errorf("the NodeClass's image: %q", got)
	}
}

func TestDiskSizeComesFromTheEnvironment(t *testing.T) {
	t.Setenv("FERRY_MACHINE_DISK_GI", "64")
	if got := configFromEnv().nodeClass().Spec.DiskGi; got != 64 {
		t.Errorf("node class disk %d", got)
	}
}
