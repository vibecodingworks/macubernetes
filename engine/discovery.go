package main

import (
	"context"
	"errors"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"

	"k8s.io/client-go/tools/clientcmd"
)

type configSource struct {
	File     string `json:"file"`
	Contexts int    `json:"contexts"`
}

// Discovery is an explicit, read-only operation. Neither the RPC payload nor
// KUBECONFIG is an input to the directory choice.
func discover(ctx context.Context) ([]configSource, error) {
	home, err := os.UserHomeDir()
	if err != nil || !filepath.IsAbs(home) {
		return nil, errors.New("无法确定用户主目录。")
	}
	return discoverDirectory(ctx, filepath.Join(home, ".kube"))
}

func discoverDirectory(ctx context.Context, dir string) ([]configSource, error) {
	results := make([]configSource, 0)
	info, err := os.Lstat(dir)
	if os.IsNotExist(err) || err == nil && !info.IsDir() {
		return results, nil
	}
	if err != nil {
		return nil, errors.New("无法访问 .kube 目录，请检查读取权限。")
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, errors.New("无法打开 .kube 目录，请检查读取权限。")
	}
	defer root.Close()
	current, err := root.Stat(".")
	if err != nil || !os.SameFile(info, current) {
		return nil, errors.New(".kube 目录已变化，请重新扫描。")
	}
	// The two directories share one scan budget. Do not recurse into other
	// directories or follow a symlink to a directory, even inside .kube.
	entriesLeft, candidatesLeft := 1024, 256
	remaining := int64(32 << 20)
	scan := func(base *os.Root, folder string) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		handle, err := base.Open(".")
		if err != nil {
			return errors.New("无法读取 .kube 目录。")
		}
		defer handle.Close()
		entries, err := handle.ReadDir(entriesLeft)
		if err != nil && !errors.Is(err, io.EOF) {
			return errors.New("无法读取 .kube 目录内容。")
		}
		entriesLeft -= len(entries)
		names := make([]string, 0, len(entries)+1)
		// Try the top-level config even if ReadDir reached its entry limit.
		if folder == "" {
			names = append(names, "config")
		}
		first := len(names)
		for _, entry := range entries {
			name := entry.Name()
			if (folder == "" && name == "config") || name == "cache" || name == "http-cache" || strings.HasPrefix(name, ".") || !entry.Type().IsRegular() {
				continue
			}
			names = append(names, name)
		}
		sort.Strings(names[first:])
		for _, name := range names {
			if err := ctx.Err(); err != nil {
				return err
			}
			if remaining <= 0 || candidatesLeft <= 0 {
				break
			}
			candidatesLeft--
			data := readCandidate(base, name, remaining)
			if len(data) == 0 {
				continue
			}
			remaining -= int64(len(data))
			if count := countContexts(data); count > 0 {
				results = append(results, configSource{File: filepath.Join(dir, folder, name), Contexts: count})
			}
		}
		return nil
	}
	if err := scan(root, ""); err != nil {
		return nil, err
	}
	if entriesLeft <= 0 || candidatesLeft <= 0 || remaining <= 0 {
		return results, nil
	}
	child, err := root.Lstat("clusters")
	if err != nil || !child.IsDir() {
		return results, nil
	}
	clusters, err := root.OpenRoot("clusters")
	if err != nil {
		return results, nil
	}
	defer clusters.Close()
	if opened, err := clusters.Stat("."); err != nil || !os.SameFile(child, opened) {
		return results, nil
	}
	if err := scan(clusters, "clusters"); err != nil {
		return nil, err
	}
	if current, err := root.Lstat("clusters"); err != nil || !current.IsDir() || !os.SameFile(current, child) {
		return nil, errors.New(".kube/clusters 目录已变化，请重新扫描。")
	}
	return results, nil
}

func readCandidate(root *os.Root, name string, remaining int64) []byte {
	info, err := root.Lstat(name)
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 || info.Size() > maxManagedBytes || info.Size() > remaining {
		return nil
	}
	// Pin to the directory and verify the opened inode. Even a path swapped
	// during discovery cannot escape the root or block on a FIFO.
	f, err := root.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || !os.SameFile(st, info) || !st.Mode().IsRegular() || st.Size() != info.Size() {
		return nil
	}
	data, err := io.ReadAll(io.LimitReader(f, st.Size()+1))
	if err != nil || int64(len(data)) != st.Size() {
		return nil
	}
	return data
}

func countContexts(data []byte) int {
	cfg, err := clientcmd.Load(kubeconfigBytes(data))
	if err != nil {
		return 0
	}
	n := 0
	for name, c := range cfg.Contexts {
		if name == "" || c == nil || c.Cluster == "" || cfg.Clusters[c.Cluster] == nil {
			continue
		}
		if c.AuthInfo != "" && cfg.AuthInfos[c.AuthInfo] == nil {
			continue
		}
		u, err := url.Parse(cfg.Clusters[c.Cluster].Server)
		if err != nil || u.Hostname() == "" || (u.Scheme != "http" && u.Scheme != "https") {
			continue
		}
		n++
	}
	return n
}
