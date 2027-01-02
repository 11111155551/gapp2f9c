package core

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestModuleExportRoundTrip(t *testing.T) {
	example := filepath.Join("..", "module_example", "jsexample")
	manifest, err := os.ReadFile(filepath.Join(example, moduleManifest))
	if err != nil {
		t.Fatal(err)
	}
	code, err := os.ReadFile(filepath.Join(example, moduleEntry))
	if err != nil {
		t.Fatal(err)
	}
	engine := &nativeEngine{downloader: &Downloader{cfg: Config{dataDir: t.TempDir()}}, cacheDirectory: t.TempDir()}
	ctx := context.Background()
	t.Cleanup(func() { _, _ = engine.uninstallModule("jsexample") })

	prepared, err := engine.prepareModule(ctx, testModulePackage(t, "", map[string]string{
		moduleManifest: string(manifest), moduleEntry: string(code),
	}), "", "", false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := engine.installModule(prepared.Token); err != nil {
		t.Fatal(err)
	}

	// 单个导出：文件名带模块名与版本，内容与原文件逐字一致且可重新 prepare。
	exported, err := engine.exportModule("jsexample")
	if err != nil {
		t.Fatal(err)
	}
	if exported["count"] != 1 || !strings.HasSuffix(exported["fileName"].(string), ".zip") {
		t.Fatalf("export = %v", exported)
	}
	raw, err := os.ReadFile(exported["file"].(string))
	if err != nil {
		t.Fatal(err)
	}
	gotManifest, gotCode, err := modulePackageFiles(raw)
	if err != nil || string(gotManifest) != string(manifest) || string(gotCode) != string(code) {
		t.Fatalf("round trip mismatch: %v", err)
	}
	if _, err := engine.prepareModule(ctx, exported["file"].(string), "", "", false); err != nil {
		t.Fatalf("exported package cannot be prepared again: %v", err)
	}

	// 不存在的模块导出必须报错，不假装成功。
	if _, err := engine.exportModule("no-such-module"); err == nil {
		t.Fatal("export of missing module succeeded")
	}

	// 全部导出：zip 套 zip，导入展开后逐个可 prepare；普通模块 zip 不展开。
	all, err := engine.exportModule("")
	if err != nil || all["count"] != 1 {
		t.Fatalf("export all = %v, %v", all, err)
	}
	expanded, err := engine.expandModuleArchive(all["file"].(string))
	if err != nil {
		t.Fatal(err)
	}
	files := expanded["files"].([]string)
	if len(files) != 1 {
		t.Fatalf("expanded = %v", files)
	}
	info, err := engine.prepareModule(ctx, files[0], "", "", false)
	if err != nil || info.ID != "jsexample" {
		t.Fatalf("prepare expanded = %+v, %v", info, err)
	}
	single, err := engine.expandModuleArchive(exported["file"].(string))
	if err != nil || len(single["files"].([]string)) != 1 ||
		single["files"].([]string)[0] != exported["file"].(string) {
		t.Fatalf("single expand = %v, %v", single, err)
	}
}
