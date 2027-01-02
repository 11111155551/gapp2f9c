package core

import (
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
)

const bundledRemovedFile = ".bundled-removed.json"

// 记录上次播种的内置模块内容指纹。内置模块随 App 更新时（指纹变化）
// 必须覆盖已安装的旧副本——哪怕新版版本号更低（如红果定版改名
// 「推荐」红果 1.0.1，低于旧的 1.0.18-DQ/1.0.23），只比版本号
// 会让老用户一直用旧模块。无记录的老用户同样覆盖一次并补记录；
// 播种之后用户手动安装的更新版不再被内置降级。
const bundledSeededFile = ".bundled-seeded.json"

//go:embed all:bundled
var embeddedModules embed.FS

var bundledModules = func() fs.FS {
	modules, err := fs.Sub(embeddedModules, "bundled")
	if err != nil {
		panic(err)
	}
	return modules
}()

type bundledModule struct {
	manifest ModuleManifest
	raw      []byte
	code     []byte
}

func readBundledModules() (map[string]bundledModule, []error) {
	entries, err := fs.ReadDir(bundledModules, ".")
	if err != nil {
		return nil, []error{err}
	}
	modules := map[string]bundledModule{}
	var failures []error
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		id := entry.Name()
		raw, err := fs.ReadFile(bundledModules, path.Join(id, moduleManifest))
		if err != nil {
			failures = append(failures, err)
			continue
		}
		code, err := fs.ReadFile(bundledModules, path.Join(id, moduleEntry))
		if err != nil {
			failures = append(failures, err)
			continue
		}
		var manifest ModuleManifest
		if err := json.Unmarshal(raw, &manifest); err != nil || manifest.ID != id || !moduleIDPattern.MatchString(id) {
			failures = append(failures, errors.New("内置模块 "+id+" 的清单无效"))
			continue
		}
		modules[id] = bundledModule{manifest: manifest, raw: raw, code: code}
	}
	return modules, failures
}

func isBundledModule(id string) bool {
	info, err := fs.Stat(bundledModules, id)
	return err == nil && info.IsDir()
}

func (d *Downloader) installBundledModulesLocked() {
	modules, failures := readBundledModules()
	for _, err := range failures {
		d.recordModuleFailure("", err)
	}
	removed := d.removedBundledModules()
	seeded := d.seededBundledModules()
	seededChanged := false
	for id, module := range modules {
		if removed[id] {
			continue
		}
		fingerprint := bundledFingerprint(module)
		installed, err := readModuleManifest(filepath.Join(d.moduleRoot(), id))
		// 内置内容与上次播种不同（App 更新了内置模块，或老用户
		// 还没有播种记录）：以随包版本为准覆盖一次，不比版本号。
		// 指纹相同则沿用旧规则：只升级比已安装更新的内置版本，
		// 用户手动安装的更新版保留。
		if err == nil && seeded[id] == fingerprint &&
			!newerModuleVersion(module.manifest.Version, installed.manifest.Version) {
			continue
		}
		if err := d.writeModuleLocked(id, module.raw, module.code); err != nil {
			d.recordModuleFailure(id, err)
			continue
		}
		if seeded[id] != fingerprint {
			seeded[id] = fingerprint
			seededChanged = true
		}
	}
	if seededChanged {
		if err := d.saveSeededBundledModules(seeded); err != nil {
			d.recordModuleFailure("", err)
		}
	}
}

func bundledFingerprint(module bundledModule) string {
	hash := sha256.New()
	hash.Write(module.raw)
	hash.Write([]byte{0})
	hash.Write(module.code)
	return hex.EncodeToString(hash.Sum(nil))
}

func (d *Downloader) seededBundledModules() map[string]string {
	seeded := map[string]string{}
	raw, err := os.ReadFile(filepath.Join(d.moduleRoot(), bundledSeededFile))
	if err != nil {
		return seeded
	}
	_ = json.Unmarshal(raw, &seeded)
	return seeded
}

func (d *Downloader) saveSeededBundledModules(seeded map[string]string) error {
	raw, err := json.Marshal(seeded)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(d.moduleRoot(), 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(d.moduleRoot(), bundledSeededFile), raw, 0o600)
}

func (d *Downloader) removedBundledModules() map[string]bool {
	removed := map[string]bool{}
	raw, err := os.ReadFile(filepath.Join(d.moduleRoot(), bundledRemovedFile))
	if err != nil {
		return removed
	}
	var ids []string
	if json.Unmarshal(raw, &ids) == nil {
		for _, id := range ids {
			removed[id] = true
		}
	}
	return removed
}

func (d *Downloader) markBundledRemoved(id string, removed bool) error {
	set := d.removedBundledModules()
	if !isBundledModule(id) || set[id] == removed {
		return nil
	}
	if removed {
		set[id] = true
	} else {
		delete(set, id)
	}
	ids := make([]string, 0, len(set))
	for name := range set {
		ids = append(ids, name)
	}
	sort.Strings(ids)
	raw, err := json.Marshal(ids)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(d.moduleRoot(), 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(d.moduleRoot(), bundledRemovedFile), raw, 0o600)
}

func newerModuleVersion(candidate, current string) bool {
	parse := func(version string) []int {
		parts := strings.Split(version, ".")
		if len(parts) != 3 {
			return nil
		}
		numbers := make([]int, 3)
		for index, part := range parts {
			number, err := strconv.Atoi(part)
			if err != nil || number < 0 {
				return nil
			}
			numbers[index] = number
		}
		return numbers
	}
	next, installed := parse(candidate), parse(current)
	return next != nil && installed != nil && slices.Compare(next, installed) > 0
}

func bundledIndexEntries() []moduleIndexEntry {
	modules, _ := readBundledModules()
	entries := make([]moduleIndexEntry, 0, len(modules))
	for _, module := range modules {
		entries = append(entries, moduleIndexEntry{ID: module.manifest.ID, Name: module.manifest.Name, Version: module.manifest.Version,
			Description: module.manifest.Description, API: module.manifest.API, Adult: *module.manifest.Adult, Bundled: true})
	}
	sort.Slice(entries, func(a, b int) bool { return entries[a].ID < entries[b].ID })
	return entries
}
