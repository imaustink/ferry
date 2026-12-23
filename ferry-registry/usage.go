package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
)

// storeUsage is what `ferry system df` shows for the registry: how many
// images it holds, how many of them keep does not name, the bytes its blobs
// take, and the bytes `prune` with the same keep would give back -- the blobs
// only unnamed images reach, and any nothing reaches at all.
type storeUsage struct {
	Images       int
	Unreferenced int
	Total        int64
	Reclaimable  int64
}

func usageOf(store string, keep []string) (storeUsage, error) {
	var u storeUsage
	if _, err := os.Stat(filepath.Join(store, "index.json")); errors.Is(err, fs.ErrNotExist) {
		return u, nil
	}
	kept := map[string]bool{}
	for _, name := range keep {
		if n := normalize(name); n != "" {
			kept[n] = true
		}
	}
	idx, err := readIndex(store)
	if err != nil {
		return u, err
	}
	live := map[string]bool{}
	for _, entry := range idx.Manifests {
		name := entry.Annotations[annotationImageName]
		if name == "" {
			continue
		}
		u.Images++
		if !kept[name] {
			u.Unreferenced++
			continue
		}
		if err := walk(store, entry, func(d descriptor) error {
			live[d.Digest[len("sha256:"):]] = true
			return nil
		}); err != nil {
			return u, err
		}
	}
	dir := filepath.Join(store, "blobs", "sha256")
	entries, err := os.ReadDir(dir)
	if errors.Is(err, fs.ErrNotExist) {
		return u, nil
	}
	if err != nil {
		return u, err
	}
	for _, e := range entries {
		info, err := e.Info()
		if err != nil {
			continue
		}
		u.Total += info.Size()
		if !live[e.Name()] {
			u.Reclaimable += info.Size()
		}
	}
	return u, nil
}

// tag gives the image src names a second name, dst, replacing whatever dst
// named before: `ferry image tag`, so a machine pulling the new name finds the
// image a node on this Mac already answers to by it.
func tag(store, src, dst string) error {
	from, to := normalize(src), normalize(dst)
	if from == "" || to == "" {
		return fmt.Errorf("tag needs two names")
	}
	if _, err := os.Stat(filepath.Join(store, "index.json")); errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("%s: %w", from, fs.ErrNotExist)
	}
	unlock, err := lock(store)
	if err != nil {
		return err
	}
	defer unlock()
	current, err := readIndex(store)
	if err != nil {
		return err
	}
	var source *descriptor
	for i := range current.Manifests {
		if current.Manifests[i].Annotations[annotationImageName] == from {
			d := current.Manifests[i]
			source = &d
			break
		}
	}
	if source == nil {
		return fmt.Errorf("%s: %w", from, fs.ErrNotExist)
	}
	if from == to {
		return nil
	}
	kept := current.Manifests[:0]
	for _, entry := range current.Manifests {
		if entry.Annotations[annotationImageName] != to {
			kept = append(kept, entry)
		}
	}
	tagged := *source
	tagged.Annotations = map[string]string{annotationImageName: to}
	current.Manifests = append(kept, tagged)
	data, err := json.MarshalIndent(current, "", "  ")
	if err != nil {
		return err
	}
	if err := writeFile(filepath.Join(store, "index.json"), data); err != nil {
		return err
	}
	// dst may have named another image, whose blobs nothing reaches now.
	if err := collect(store, current); err != nil {
		return fmt.Errorf("collecting unused blobs: %w", err)
	}
	return nil
}
