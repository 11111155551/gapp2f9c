package core

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSubscriptionUpsertDedup(t *testing.T) {
	a := &proxyAgent{engine: &nativeEngine{directory: t.TempDir()}, settings: proxyAgentSettings{}}
	a.mu.Lock()
	a.upsertSubscriptionLocked("https://a.com/sub", "A")
	a.upsertSubscriptionLocked("https://b.com/sub", "B")
	if len(a.settings.Subscriptions) != 2 {
		t.Fatalf("应保存 2 条，实际 %d", len(a.settings.Subscriptions))
	}
	if a.settings.ActiveSubscription != "https://b.com/sub" {
		t.Fatalf("激活应为 b，实际 %s", a.settings.ActiveSubscription)
	}
	// 同 URL 更新名称，不重复追加。
	a.upsertSubscriptionLocked("https://a.com/sub", "A2")
	if len(a.settings.Subscriptions) != 2 {
		t.Fatalf("去重后应仍为 2 条，实际 %d", len(a.settings.Subscriptions))
	}
	if a.settings.Subscriptions[0].Name != "A2" {
		t.Fatalf("名称应更新为 A2，实际 %s", a.settings.Subscriptions[0].Name)
	}
	a.mu.Unlock()
}

func TestSubscriptionRemoveFallback(t *testing.T) {
	a := &proxyAgent{engine: &nativeEngine{directory: t.TempDir()}, settings: proxyAgentSettings{}}
	a.mu.Lock()
	a.upsertSubscriptionLocked("https://a.com/sub", "A")
	a.upsertSubscriptionLocked("https://b.com/sub", "B")
	a.removeSubscriptionLocked("https://b.com/sub")
	if len(a.settings.Subscriptions) != 1 {
		t.Fatalf("删除后应剩 1 条，实际 %d", len(a.settings.Subscriptions))
	}
	if a.settings.ActiveSubscription != "https://a.com/sub" {
		t.Fatalf("激活应回退到 a，实际 %s", a.settings.ActiveSubscription)
	}
	a.removeSubscriptionLocked("https://a.com/sub")
	if len(a.settings.Subscriptions) != 0 || a.settings.ActiveSubscription != "" {
		t.Fatalf("删空后列表与激活应清空，实际 %+v / %s", a.settings.Subscriptions, a.settings.ActiveSubscription)
	}
	a.mu.Unlock()
}

func TestSubscriptionLegacyMigratedOnLoad(t *testing.T) {
	dir := t.TempDir()
	legacy := map[string]any{
		"subscriptionUrl":  "https://old.com/sub",
		"subscriptionName": "旧订阅",
		"enabled":          true,
	}
	raw, _ := json.Marshal(legacy)
	if err := os.WriteFile(filepath.Join(dir, "proxy-agent.json"), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	a := &proxyAgent{engine: &nativeEngine{directory: dir}}
	a.load()
	if len(a.settings.Subscriptions) != 1 {
		t.Fatalf("旧单条应迁移为 1 条，实际 %d", len(a.settings.Subscriptions))
	}
	if a.settings.Subscriptions[0].URL != "https://old.com/sub" {
		t.Fatalf("迁移 URL 不符：%s", a.settings.Subscriptions[0].URL)
	}
	if a.settings.ActiveSubscription != "https://old.com/sub" {
		t.Fatalf("激活应指向迁移条目，实际 %s", a.settings.ActiveSubscription)
	}
}

func TestIsValidUnicastIP(t *testing.T) {
	invalid := []string{
		"0.0.0.0", "0.1.2.3", "127.0.0.1", "169.254.1.1",
		"224.0.0.1", "255.255.255.255", "240.1.2.3",
		"", "not-an-ip", "::1",
	}
	for _, ip := range invalid {
		if isValidUnicastIP(ip) {
			t.Errorf("无效地址应被过滤：%q", ip)
		}
	}
	valid := []string{"8.8.8.8", "1.1.1.1", "10.0.0.1", "2606:4700::4700"}
	for _, ip := range valid {
		if !isValidUnicastIP(ip) {
			t.Errorf("合法地址应保留：%q", ip)
		}
	}
}

func TestSubscriptionDeletePersistsOnLoad(t *testing.T) {
	dir := t.TempDir()
	a := &proxyAgent{engine: &nativeEngine{directory: dir}}
	a.load()
	a.mu.Lock()
	a.upsertSubscriptionLocked("https://a.com/sub", "A")
	a.upsertSubscriptionLocked("https://b.com/sub", "B")
	a.saveLocked()
	a.mu.Unlock()

	b := &proxyAgent{engine: &nativeEngine{directory: dir}}
	b.load()
	if len(b.settings.Subscriptions) != 2 {
		t.Fatalf("重载应保留 2 条，实际 %d", len(b.settings.Subscriptions))
	}
	b.mu.Lock()
	b.removeSubscriptionLocked("https://b.com/sub")
	b.saveLocked()
	b.mu.Unlock()

	c := &proxyAgent{engine: &nativeEngine{directory: dir}}
	c.load()
	if len(c.settings.Subscriptions) != 1 || c.settings.Subscriptions[0].URL != "https://a.com/sub" {
		t.Fatalf("删除后重载应只剩 a，实际 %+v", c.settings.Subscriptions)
	}
}

// TestProxyAgentActionCamelCaseCommandMatches 锁定命令分发按驼峰原样匹配：
// 前端发的是 deleteSubscription/applySubscription 这类驼峰命令，后端 switch
// 不能再 ToLower，否则含大写的命令会全部落到 default「未知的代理操作」。
func TestProxyAgentActionCamelCaseCommandMatches(t *testing.T) {
	dir := t.TempDir()
	eng := &nativeEngine{directory: dir}
	a := eng.proxyAgent()
	a.mu.Lock()
	a.upsertSubscriptionLocked("https://a.com/sub", "A")
	a.upsertSubscriptionLocked("https://b.com/sub", "B")
	a.saveLocked()
	a.mu.Unlock()

	if _, err := eng.proxyAgentAction(nativeInput{
		Command: "deleteSubscription", Source: "https://b.com/sub",
	}); err != nil {
		t.Fatalf("deleteSubscription 应命中对应分支，实际报错：%v", err)
	}
	if len(a.settings.Subscriptions) != 1 {
		t.Fatalf("删除后应剩 1 条，实际 %d", len(a.settings.Subscriptions))
	}

	// 未识别命令仍应走 default 报未知操作。
	_, err := eng.proxyAgentAction(nativeInput{Command: "noSuchCommand"})
	if err == nil || !strings.Contains(err.Error(), "未知的代理操作") {
		t.Fatalf("未识别命令应报未知操作，实际 %v", err)
	}
}
