package core

import (
	"archive/zip"
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// 模块导出：已装模块在 moduleRoot/<id>/ 下只有 manifest.json + main.js
// 两份文件（手动安装、在线仓库、内置都走同一存储），导出就是把这两份
// 原样打成根目录 zip，与「选择本地文件安装」的导入格式完全一致，
// 往返无损（名称/版本/脚本/配置都在 manifest 与 main.js 里）。
// 全部导出打成一个 zip，里面每个模块一个 <名称>-<版本>.zip；
// 导入端 expandModuleArchive 识别这种 zip 套 zip 并展开逐个安装。

const moduleExportFolder = "module-exports"

// modulePackageBytesForExport 读取一个已装模块的 manifest+main.js 并打包。
// 磁盘上没有时回退内置嵌入副本（内置模块被卸载后不在已装列表，
// 但单导时仍能导出原版）；都没有则报错，不假装成功。
func (engine *nativeEngine) modulePackageBytesForExport(id string) (manifest ModuleManifest, raw []byte, err error) {
	if id == "" || !filepath.IsLocal(id) || filepath.Base(id) != id || strings.HasPrefix(id, ".") {
		return manifest, nil, errors.New("模块标识无效")
	}
	directory := filepath.Join(engine.downloader.moduleRoot(), id)
	manifestRaw, manifestErr := os.ReadFile(filepath.Join(directory, moduleManifest))
	code, codeErr := os.ReadFile(filepath.Join(directory, moduleEntry))
	if manifestErr != nil || codeErr != nil {
		// 回退内置嵌入副本。
		if bundled, failures := readBundledModules(); len(failures) == 0 {
			if module, ok := bundled[id]; ok {
				manifestRaw, code = module.raw, module.code
				manifestErr, codeErr = nil, nil
			}
		}
	}
	if manifestErr != nil || codeErr != nil {
		return manifest, nil, fmt.Errorf("模块 %s 的文件不完整，无法导出", id)
	}
	module, err := parseModule(manifestRaw, code)
	if err != nil {
		return manifest, nil, fmt.Errorf("模块 %s 已损坏，无法导出：%w", id, err)
	}
	raw, err = zipModuleFiles(manifestRaw, code)
	return module.manifest, raw, err
}

// exportFileName 生成导出文件名：模块名-版本.zip，清掉路径非法字符。
func exportFileName(manifest ModuleManifest) string {
	name := strings.TrimSpace(manifest.Name)
	if name == "" {
		name = manifest.ID
	}
	name = strings.Map(func(r rune) rune {
		if strings.ContainsRune(`\/:*?"<>|`, r) || r < 0x20 {
			return '-'
		}
		return r
	}, name)
	if version := strings.TrimSpace(manifest.Version); version != "" {
		name += "-" + version
	}
	return name + ".zip"
}

// exportModule 导出单个模块（id 非空）或全部已装模块（id 为空）。
// 结果 zip 写到缓存目录，返回路径与建议文件名，由界面层读出后
// 走系统保存对话框；skipped 列出全部导出时跳过的损坏模块。
func (engine *nativeEngine) exportModule(id string) (map[string]any, error) {
	folder := filepath.Join(engine.cacheDirectory, moduleExportFolder)
	if err := os.MkdirAll(folder, 0o700); err != nil {
		return nil, err
	}
	// 清理旧导出临时文件，避免缓存堆积。
	if entries, err := os.ReadDir(folder); err == nil {
		cutoff := time.Now().Add(-modulePackageTTL)
		for _, entry := range entries {
			if info, err := entry.Info(); err == nil && info.ModTime().Before(cutoff) {
				_ = os.Remove(filepath.Join(folder, entry.Name()))
			}
		}
	}
	write := func(fileName string, raw []byte) (map[string]any, error) {
		token := make([]byte, 8)
		_, _ = rand.Read(token)
		target := filepath.Join(folder, hex.EncodeToString(token)+".zip")
		if err := os.WriteFile(target, raw, 0o600); err != nil {
			return nil, err
		}
		return map[string]any{"file": target, "fileName": fileName}, nil
	}

	if id != "" {
		manifest, raw, err := engine.modulePackageBytesForExport(id)
		if err != nil {
			return nil, err
		}
		result, err := write(exportFileName(manifest), raw)
		if err != nil {
			return nil, err
		}
		result["count"] = 1
		result["skipped"] = []string{}
		return result, nil
	}

	entries, err := os.ReadDir(engine.downloader.moduleRoot())
	if errors.Is(err, os.ErrNotExist) {
		return nil, errors.New("还没有安装模块，没有可导出的内容")
	}
	if err != nil {
		return nil, err
	}
	ids := []string{}
	for _, entry := range entries {
		if entry.IsDir() && !strings.HasPrefix(entry.Name(), ".") {
			ids = append(ids, entry.Name())
		}
	}
	sort.Strings(ids)
	var buffer bytes.Buffer
	writer := zip.NewWriter(&buffer)
	used := map[string]int{}
	skipped := []string{}
	count := 0
	for _, moduleID := range ids {
		manifest, raw, err := engine.modulePackageBytesForExport(moduleID)
		if err != nil {
			skipped = append(skipped, moduleID)
			continue
		}
		name := exportFileName(manifest)
		if used[name] > 0 {
			// 重名不覆盖：同名模块加序号区分。
			name = fmt.Sprintf("%s (%d).zip", strings.TrimSuffix(name, ".zip"), used[name]+1)
		}
		used[exportFileName(manifest)]++
		header := &zip.FileHeader{Name: name, Method: zip.Deflate}
		header.SetModTime(time.Now())
		entry, err := writer.CreateHeader(header)
		if err != nil {
			return nil, err
		}
		if _, err := entry.Write(raw); err != nil {
			return nil, err
		}
		count++
	}
	if err := writer.Close(); err != nil {
		return nil, err
	}
	if count == 0 {
		return nil, errors.New("没有可导出的模块（已装模块文件均不完整）")
	}
	fileName := fmt.Sprintf("小果影视模块导出-%s.zip", time.Now().Format("20060102-1504"))
	result, err := write(fileName, buffer.Bytes())
	if err != nil {
		return nil, err
	}
	result["count"] = count
	result["skipped"] = skipped
	return result, nil
}

// expandModuleArchive 导入端展开：普通模块 zip 原样返回 [file]；
// 全部导出的 zip（里面是多个模块 zip、无 manifest）把内层 zip
// 逐个写到缓存并返回路径列表，界面层逐个走现有安装流程。
func (engine *nativeEngine) expandModuleArchive(file string) (map[string]any, error) {
	raw, err := readModulePackage(file)
	if err != nil {
		// 全部导出包可能超过单模块 8MB 上限，按更大上限再读一次。
		handle, openErr := os.Open(file)
		if openErr != nil {
			return nil, err
		}
		defer handle.Close()
		raw, err = readLimitedBody(handle, 128<<20)
		if err != nil {
			return nil, err
		}
	}
	archive, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil {
		return nil, errors.New("安装包不是有效的 zip 文件")
	}
	hasManifest := false
	var inner []*zip.File
	for _, entry := range archive.File {
		name := strings.TrimPrefix(strings.ReplaceAll(entry.Name, `\`, "/"), "./")
		if path.Base(name) == moduleManifest {
			hasManifest = true
		}
		if strings.HasSuffix(strings.ToLower(name), ".zip") && !entry.FileInfo().IsDir() {
			inner = append(inner, entry)
		}
	}
	if hasManifest || len(inner) == 0 {
		return map[string]any{
			"files":    []string{file},
			"names":    []string{path.Base(file)},
			"failures": []string{},
		}, nil
	}
	folder := filepath.Join(engine.cacheDirectory, modulePackageFolder)
	if err := os.MkdirAll(folder, 0o700); err != nil {
		return nil, err
	}
	files := []string{}
	names := []string{}
	failures := []string{}
	for index, entry := range inner {
		// 单个内层包坏掉只跳过它自己，不能中断后面几百个模块。
		data, err := readPackageFile(entry, modulePackageBytes)
		if err != nil {
			failures = append(failures, fmt.Sprintf("%s：%v", path.Base(entry.Name), err))
			continue
		}
		token := make([]byte, 8)
		_, _ = rand.Read(token)
		target := filepath.Join(folder, fmt.Sprintf("import-%s-%d.zip", hex.EncodeToString(token), index))
		if err := os.WriteFile(target, data, 0o600); err != nil {
			failures = append(failures, fmt.Sprintf("%s：%v", path.Base(entry.Name), err))
			continue
		}
		files = append(files, target)
		names = append(names, path.Base(entry.Name))
	}
	return map[string]any{"files": files, "names": names, "failures": failures}, nil
}
