package core

import "testing"

// 内置红果必须随包出厂：全新安装打开 App，限制级默认关时
// 只有红果且必须能用。bundled 目录为空时首页会报
// 「当前版本不包含此站源」，此测试防止再次漏打。
func TestBundledHongguoSeededOnFreshInstall(t *testing.T) {
	modules, failures := readBundledModules()
	if len(failures) > 0 {
		t.Fatalf("bundled failures: %v", failures)
	}
	hongguo, ok := modules["hongguo"]
	if !ok {
		t.Fatal("bundled hongguo module missing from package")
	}
	if hongguo.manifest.Adult == nil || *hongguo.manifest.Adult {
		t.Fatal("hongguo must be non-adult so it shows with restricted mode off")
	}

	engine := &nativeEngine{
		downloader:     &Downloader{cfg: Config{dataDir: t.TempDir()}},
		cacheDirectory: t.TempDir(),
	}
	d := engine.downloader
	d.loadModules()
	t.Cleanup(func() { Unregister("hongguo") })
	if !nativeSourceAvailable("hongguo") {
		t.Fatal("hongguo not registered after fresh-install loadModules")
	}
	found := false
	for _, info := range engine.sourceList() {
		if info.ID == "hongguo" {
			found = true
			if !info.Available || info.Adult {
				t.Fatalf("hongguo source info = %+v", info)
			}
		}
	}
	if !found {
		t.Fatal("hongguo missing from source list")
	}
}
