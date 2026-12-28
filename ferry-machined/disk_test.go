package main

import (
	"os"
	"path/filepath"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

func TestMakeDataDisk(t *testing.T) {
	path := filepath.Join(t.TempDir(), "m.ext4.data.ext4")
	if err := makeDataDisk(path, 20); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil || info.Size() != 20<<30 {
		t.Fatalf("data disk: %v, %v", info, err)
	}
	// A name reused by a machine that asks for no disk does not inherit one.
	if err := makeDataDisk(path, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Errorf("an earlier machine's data disk survived: %v", err)
	}
}

func TestDiskSizeRoundsUp(t *testing.T) {
	for disk, want := range map[string]int64{"": 0, "40Gi": 40, "500Mi": 1, "1Ti": 1024} {
		item := &unstructured.Unstructured{Object: map[string]any{"spec": map[string]any{}}}
		if disk != "" {
			_ = unstructured.SetNestedField(item.Object, disk, "spec", "disk")
		}
		_, _, got, _, err := spec(item)
		if err != nil || got != want {
			t.Errorf("spec.disk %q: %d GiB, %v; want %d", disk, got, err, want)
		}
	}
}
