package core

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	modulePackageBytes  = 8 << 20
	moduleManifestBytes = 64 << 10
	modulePackageFolder = "module-packages"
	modulePackageTTL    = time.Hour
)

var modulePackageToken = regexp.MustCompile(`^[0-9a-f]{32}$`)

type nativeModuleDynamicHosts struct {
	Mode              string   `json:"mode"`
	Sources           []string `json:"sources,omitempty"`
	Max               int      `json:"max"`
	HTTPSOnly         bool     `json:"httpsOnly"`
	IncludeSubdomains bool     `json:"includeSubdomains,omitempty"`
	Active            []string `json:"active,omitempty"`
}

type nativeModuleInfo struct {
	ID            string                    `json:"id"`
	Name          string                    `json:"name"`
	Version       string                    `json:"version"`
	Description   string                    `json:"description"`
	API           int                       `json:"api,omitempty"`
	Hosts         []string                  `json:"hosts"`
	DynamicHosts  *nativeModuleDynamicHosts `json:"dynamicHosts,omitempty"`
	Capabilities  []string                  `json:"capabilities"`
	Adult         bool                      `json:"adult"`
	RequiresLogin bool                      `json:"requiresLogin,omitempty"`
	Installed     bool                      `json:"installed"`
	Bundled       bool                      `json:"bundled,omitempty"`
	Previous      string                    `json:"previous,omitempty"`
	Token         string                    `json:"token,omitempty"`
	Error         string                    `json:"error,omitempty"`
	Runtime       string                    `json:"runtime,omitempty"`
	ConfigURL     string                    `json:"configUrl,omitempty"`
}

func moduleInfo(manifest ModuleManifest) nativeModuleInfo {
	var dynamic *nativeModuleDynamicHosts
	if cfg := manifest.DynamicHosts; cfg != nil {
		dynamic = &nativeModuleDynamicHosts{
			Mode:              cfg.Mode,
			Sources:           cfg.Sources,
			Max:               cfg.effectiveMax(),
			HTTPSOnly:         cfg.httpsOnly(),
			IncludeSubdomains: cfg.IncludeSubdomains,
		}
	}
	return nativeModuleInfo{
		ID:            manifest.ID,
		Name:          manifest.Name,
		Version:       manifest.Version,
		Description:   manifest.Description,
		API:           manifest.API,
		Hosts:         manifest.Hosts,
		DynamicHosts:  dynamic,
		Capabilities:  manifest.Capabilities,
		Adult:         *manifest.Adult,
		RequiresLogin: manifest.RequiresLogin,
		Runtime:       manifest.Runtime,
		ConfigURL:     catvodConfigURL(manifest),
		// 能从磁盘读到 manifest，就说明这个模块确实装在机器上。
		// 之前这里忘了置位，界面层按 installed 过滤后一个都筛不出来。
		Installed: true,
	}
}

func (engine *nativeEngine) activeModuleDynamicHosts(module *jsModule) []string {
	if module == nil || module.manifest.DynamicHosts == nil {
		return nil
	}
	if p, ok := engine.downloader.provider(module.manifest.ID); ok {
		if active, ok := p.(*jsProvider); ok {
			return active.module.dynamicHostsSnapshot()
		}
	}
	return engine.downloader.readStoredDynamicHosts(module)
}

func (engine *nativeEngine) modules() ([]nativeModuleInfo, error) {
	entries, err := os.ReadDir(engine.downloader.moduleRoot())
	if errors.Is(err, os.ErrNotExist) {
		return []nativeModuleInfo{}, nil
	}
	if err != nil {
		return nil, err
	}
	items := []nativeModuleInfo{}
	for _, entry := range entries {
		if !entry.IsDir() || strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		module, err := readModuleManifest(filepath.Join(engine.downloader.moduleRoot(), entry.Name()))
		if err != nil {
			items = append(items, nativeModuleInfo{ID: entry.Name(), Name: entry.Name(), Error: err.Error()})
			continue
		}
		info := moduleInfo(module.manifest)
		info.Bundled = isBundledModule(module.manifest.ID)
		if info.DynamicHosts != nil {
			info.DynamicHosts.Active = engine.activeModuleDynamicHosts(module)
		}
		if !registeredProviderSource(module.manifest.ID) {
			info.Error = "模块未能加载，详见诊断日志"
		}
		items = append(items, info)
	}
	return items, nil
}

func (engine *nativeEngine) prepareModule(ctx context.Context, file, address, indexed string, bundled bool) (nativeModuleInfo, error) {
	var raw []byte
	var err error
	switch {
	case indexed != "":
		raw, err = engine.indexedModulePackage(ctx, indexed, bundled, address)
	case address != "":
		raw, err = engine.downloadModulePackage(ctx, address)
	default:
		raw, err = readModulePackage(file)
	}
	if err != nil {
		return nativeModuleInfo{}, err
	}
	module, err := unpackModule(raw)
	if err != nil {
		return nativeModuleInfo{}, err
	}
	if indexed != "" && module.manifest.ID != indexed {
		return nativeModuleInfo{}, fmt.Errorf("索引里的 %s 实际是模块 %s", indexed, module.manifest.ID)
	}
	if err := moduleConflict(module.manifest); err != nil {
		return nativeModuleInfo{}, err
	}
	folder := filepath.Join(engine.cacheDirectory, modulePackageFolder)
	if err := os.MkdirAll(folder, 0o700); err != nil {
		return nativeModuleInfo{}, err
	}
	if entries, err := os.ReadDir(folder); err == nil {
		cutoff := time.Now().Add(-modulePackageTTL)
		for _, entry := range entries {
			if info, err := entry.Info(); err == nil && info.ModTime().Before(cutoff) {
				_ = os.Remove(filepath.Join(folder, entry.Name()))
			}
		}
	}
	token := make([]byte, 16)
	_, _ = rand.Read(token)
	info := moduleInfo(module.manifest)
	// 预览阶段还不知道这台机器上装没装：先按「未安装」处理，
	// 下面读到磁盘上的 manifest 再置位。
	// 以前直接沿用 moduleInfo 里的 true，于是新装任何一个模块，
	// 弹窗标题都写「更新 xxx？」，看着就像「卸载没生效、还在更新」。
	info.Installed = false
	info.Token = hex.EncodeToString(token)
	info.Bundled = isBundledModule(module.manifest.ID)
	if err := os.WriteFile(filepath.Join(folder, info.Token+".zip"), raw, 0o600); err != nil {
		return nativeModuleInfo{}, err
	}
	if installed, err := readModuleManifest(filepath.Join(engine.downloader.moduleRoot(), module.manifest.ID)); err == nil {
		info.Installed, info.Previous = true, installed.manifest.Version
	}
	return info, nil
}

func (engine *nativeEngine) installModule(token string) (map[string]any, error) {
	if !modulePackageToken.MatchString(token) {
		return nil, errors.New("安装包已失效，请重新选择")
	}
	staged := filepath.Join(engine.cacheDirectory, modulePackageFolder, token+".zip")
	raw, err := os.ReadFile(staged)
	if err != nil {
		return nil, errors.New("安装包已失效，请重新选择")
	}
	manifest, code, err := modulePackageFiles(raw)
	if err != nil {
		return nil, err
	}
	module, err := parseModule(manifest, code)
	if err != nil {
		return nil, err
	}
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	if err := moduleConflict(module.manifest); err != nil {
		return nil, err
	}
	id := module.manifest.ID
	if err := d.writeModuleLocked(id, manifest, code); err != nil {
		return nil, err
	}
	if err := d.markBundledRemoved(id, false); err != nil {
		return nil, err
	}
	_ = os.Remove(staged)
	d.replaceModuleLocked(module)
	if !registeredProviderSource(id) {
		return nil, errors.New("模块已写入但未能加载，详见诊断日志")
	}
	return map[string]any{"source": id, "sources": engine.sourceList()}, nil
}

func (engine *nativeEngine) uninstallModule(name string) (map[string]any, error) {
	if name == "" || !filepath.IsLocal(name) || filepath.Base(name) != name || strings.HasPrefix(name, ".") {
		return nil, errors.New("模块标识无效")
	}
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	if err := os.RemoveAll(filepath.Join(d.moduleRoot(), name)); err != nil {
		return nil, err
	}
	d.removeModuleDynamicHosts(name)
	switch {
	case isBundledModule(name):
		// 内置站源也按「卸载就是卸载」处理：写 .bundled-removed 标记，
		// 之后启动不再把内置版写回来。
		// 以前同名替换版卸载后会恢复内置原版，结果是用户点了卸载、
		// 站源自己又回来，再点安装按钮显示成「更新」而不是「安装」。
		// 需要内置版时从「内置」页签重新安装即可（install 会清这个标记）。
		if err := d.markBundledRemoved(name, true); err != nil {
			return nil, err
		}
		d.reloadModuleLocked(name)
	default:
		d.reloadModuleLocked(name)
	}
	return map[string]any{"sources": engine.sourceList()}, nil
}

// isBundledOriginalLocked 判断磁盘上装的是否为随包内置原版（清单与脚本
// 字节与内置一致）。文件缺失/损坏视为原版，允许真正卸载清掉。
func (d *Downloader) isBundledOriginalLocked(id string) bool {
	modules, _ := readBundledModules()
	module, ok := modules[id]
	if !ok {
		return false
	}
	raw, err := os.ReadFile(filepath.Join(d.moduleRoot(), id, moduleManifest))
	if err != nil {
		return true
	}
	code, err := os.ReadFile(filepath.Join(d.moduleRoot(), id, moduleEntry))
	if err != nil {
		return true
	}
	return bytes.Equal(raw, module.raw) && bytes.Equal(code, module.code)
}

func (d *Downloader) writeModuleLocked(id string, manifest, code []byte) error {
	root := d.moduleRoot()
	temporary := filepath.Join(root, "."+id+".installing")
	if err := os.RemoveAll(temporary); err != nil {
		return err
	}
	if err := os.MkdirAll(temporary, 0o700); err != nil {
		return err
	}
	defer os.RemoveAll(temporary)
	if err := os.WriteFile(filepath.Join(temporary, moduleManifest), manifest, 0o600); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(temporary, moduleEntry), code, 0o600); err != nil {
		return err
	}
	target := filepath.Join(root, id)
	// 热替换保留模块本地持久化（catvod local 键值与刷新戳）：
	// 整目录替换会把登录态/本地存储一并删掉，更新后失效。
	preserved := map[string][]byte{}
	for _, name := range []string{catvodLocalFile, ".catvod-checked"} {
		if raw, err := os.ReadFile(filepath.Join(target, name)); err == nil &&
			len(raw) > 0 {
			preserved[name] = raw
		}
	}
	if err := os.RemoveAll(target); err != nil {
		return err
	}
	if err := os.Rename(temporary, target); err != nil {
		return err
	}
	for name, raw := range preserved {
		_ = os.WriteFile(filepath.Join(target, name), raw, 0o600)
	}
	return nil
}

func (engine *nativeEngine) downloadModulePackage(ctx context.Context, address string) ([]byte, error) {
	parsed, err := url.Parse(strings.TrimSpace(address))
	if err != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Host == "" {
		return nil, errors.New("请填写以 http:// 或 https:// 开头的安装包地址")
	}
	raw, err := engine.fetchLimited(ctx, parsed.String(), modulePackageBytes)
	if err != nil {
		return nil, fmt.Errorf("下载安装包失败：%w", err)
	}
	return raw, nil
}

func (engine *nativeEngine) fetchLimited(ctx context.Context, address string, limit int) ([]byte, error) {
	return engine.fetchLimitedUA(ctx, address, limit, "")
}

// fetchLimitedUA 同 fetchLimited，但显式设置 User-Agent（空 = 客户端默认）。
// FongMi/TVBox 接口站常按 UA 下发配置，导入链路需要伪装影视类 UA。
func (engine *nativeEngine) fetchLimitedUA(ctx context.Context, address string, limit int, userAgent string) ([]byte, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	if userAgent != "" {
		request.Header.Set("User-Agent", userAgent)
	}
	// 地址带 user:pass@ 时转 Basic Auth 头并清掉 URL 凭据，
	// 避免重定向/错误信息里带出密码。
	if request.URL.User != nil {
		password, _ := request.URL.User.Password()
		request.SetBasicAuth(request.URL.User.Username(), password)
		request.URL.User = nil
	}
	response, err := engine.downloader.client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", response.StatusCode)
	}
	return readLimitedBody(response.Body, limit)
}

func readLimitedBody(reader io.Reader, limit int) ([]byte, error) {
	raw, err := io.ReadAll(io.LimitReader(reader, int64(limit)+1))
	if err != nil {
		return nil, err
	}
	if len(raw) > limit {
		if limit >= 1<<20 {
			return nil, fmt.Errorf("文件超过 %d MB", limit>>20)
		}
		return nil, fmt.Errorf("文件超过 %d KB", limit>>10)
	}
	return raw, nil
}

func readModulePackage(file string) ([]byte, error) {
	handle, err := os.Open(file)
	if err != nil {
		return nil, errors.New("无法读取所选文件")
	}
	defer handle.Close()
	raw, err := io.ReadAll(io.LimitReader(handle, modulePackageBytes+1))
	if err != nil {
		return nil, errors.New("无法读取所选文件")
	}
	if len(raw) > modulePackageBytes {
		return nil, fmt.Errorf("安装包超过 %d MB", modulePackageBytes>>20)
	}
	return raw, nil
}

func unpackModule(raw []byte) (*jsModule, error) {
	manifest, code, err := modulePackageFiles(raw)
	if err != nil {
		return nil, err
	}
	return parseModule(manifest, code)
}

func modulePackageFiles(raw []byte) (manifest, code []byte, err error) {
	archive, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil {
		return nil, nil, errors.New("安装包不是有效的 zip 文件")
	}
	files := map[string]*zip.File{}
	var prefixes []string
	for _, file := range archive.File {
		name := strings.TrimPrefix(strings.ReplaceAll(file.Name, `\`, "/"), "./")
		files[name] = file
		if name == moduleManifest {
			prefixes = append(prefixes, "")
		} else if folder, base := path.Split(name); base == moduleManifest && strings.Count(folder, "/") == 1 {
			prefixes = append(prefixes, folder)
		}
	}
	if len(prefixes) != 1 {
		return nil, nil, fmt.Errorf("安装包根目录或唯一的文件夹里应有 %s 和 %s", moduleManifest, moduleEntry)
	}
	if manifest, err = readPackageFile(files[prefixes[0]+moduleManifest], moduleManifestBytes); err != nil {
		return nil, nil, err
	}
	if code, err = readPackageFile(files[prefixes[0]+moduleEntry], moduleEntryBytes); err != nil {
		return nil, nil, err
	}
	return manifest, code, nil
}

func readPackageFile(file *zip.File, limit int) ([]byte, error) {
	if file == nil {
		return nil, fmt.Errorf("安装包里缺少 %s", moduleEntry)
	}
	if file.UncompressedSize64 > uint64(limit) {
		return nil, fmt.Errorf("%s 超过 %d KB", path.Base(file.Name), limit>>10)
	}
	reader, err := file.Open()
	if err != nil {
		return nil, fmt.Errorf("无法解压 %s", path.Base(file.Name))
	}
	defer reader.Close()
	data, err := io.ReadAll(io.LimitReader(reader, int64(limit)+1))
	if err != nil {
		return nil, fmt.Errorf("无法解压 %s", path.Base(file.Name))
	}
	if len(data) > limit {
		return nil, fmt.Errorf("%s 超过 %d KB", path.Base(file.Name), limit>>10)
	}
	return data, nil
}

// exportModule 返回模块的清单与脚本原文，供客户端导出成可再次安装的模块包，
// 或与在线版本做逐行对比。先查已安装目录，再回退到随包内置的版本。
func (engine *nativeEngine) exportModule(source string) (map[string]any, error) {
	if source == "" || !filepath.IsLocal(source) || filepath.Base(source) != source || strings.HasPrefix(source, ".") {
		return nil, errors.New("模块标识无效")
	}
	directory := filepath.Join(engine.downloader.moduleRoot(), source)
	raw, err := os.ReadFile(filepath.Join(directory, moduleManifest))
	code, codeErr := os.ReadFile(filepath.Join(directory, moduleEntry))
	if err != nil || codeErr != nil {
		bundled, failures := readBundledModules()
		item, ok := bundled[source]
		if !ok {
			if len(failures) > 0 {
				return nil, failures[0]
			}
			return nil, errors.New("模块不存在")
		}
		raw, code = item.raw, item.code
	}
	var manifest ModuleManifest
	if err := json.Unmarshal(raw, &manifest); err != nil {
		return nil, fmt.Errorf("%s 无法解析：%w", moduleManifest, err)
	}
	return map[string]any{
		"id":       manifest.ID,
		"name":     manifest.Name,
		"version":  manifest.Version,
		"manifest": string(raw),
		"code":     string(code),
	}, nil
}

// exportModulePackage 把 prepareModule 暂存的原始安装包返回给客户端，
// 用于把在线模块直接下载到设备目录而不安装。
func (engine *nativeEngine) exportModulePackage(token string) (map[string]any, error) {
	if !modulePackageToken.MatchString(token) {
		return nil, errors.New("安装包已失效，请重新下载")
	}
	raw, err := os.ReadFile(filepath.Join(engine.cacheDirectory, modulePackageFolder, token+".zip"))
	if err != nil {
		return nil, errors.New("安装包已失效，请重新下载")
	}
	return map[string]any{
		"name": base64.StdEncoding.EncodeToString(raw),
		"size": len(raw),
	}, nil
}

// catvodConfigURL 透传爬虫站点的订阅配置地址，供已导入配置管理分组。
func catvodConfigURL(manifest ModuleManifest) string {
	if manifest.Catvod == nil {
		return ""
	}
	return manifest.Catvod.ConfigURL
}
