package core

import (
	"crypto/rand"
	"encoding/hex"
	"os"
	"path/filepath"
	"regexp"
)

// 设备号：游客账号注册/登录用（原在 app_update.go，更新/统计链
// 删除后只保留此函数，行为不变）。
var nativeInstallIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

func (engine *nativeEngine) installID() (string, error) {
	engine.installIDMu.Lock()
	defer engine.installIDMu.Unlock()
	path := filepath.Join(engine.directory, "install-id")
	if data, err := os.ReadFile(path); err == nil && nativeInstallIDPattern.Match(data) {
		return string(data), nil
	}
	buffer := make([]byte, 16)
	if _, err := rand.Read(buffer); err != nil {
		return "", err
	}
	id := hex.EncodeToString(buffer)
	if err := writeNativeCacheFile(path, []byte(id)); err != nil {
		return "", err
	}
	return id, nil
}
