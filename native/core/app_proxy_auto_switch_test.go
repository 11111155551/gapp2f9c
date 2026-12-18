package core

import (
	"testing"
	"time"
)

func newAutoSwitchTestAgent(t *testing.T, delays map[string]int) *proxyAgent {
	t.Helper()
	nodes := []proxyNode{
		{ID: "a", Name: "A", Type: "vless", Server: "a.example"},
		{ID: "b", Name: "B", Type: "vless", Server: "b.example"},
		{ID: "c", Name: "C", Type: "vless", Server: "c.example"},
	}
	return &proxyAgent{
		engine:   &nativeEngine{directory: t.TempDir()},
		settings: proxyAgentSettings{Nodes: nodes, Delays: delays},
	}
}

// 自动优选打开、未锁定时：主用切到延迟最小的可用节点。
func TestAutoSwitchPicksFastest(t *testing.T) {
	agent := newAutoSwitchTestAgent(t, map[string]int{"a": 300, "b": 50, "c": 120})
	agent.settings.AutoSwitch = true
	agent.settings.SelectedID = "a"

	agent.autoSelectBestLocked("测试")

	if agent.settings.SelectedID != "b" {
		t.Fatalf("selected = %q, want b（最快可用）", agent.settings.SelectedID)
	}
}

// 自动优选关闭：不改动主用节点。
func TestAutoSwitchRespectsDisabled(t *testing.T) {
	agent := newAutoSwitchTestAgent(t, map[string]int{"a": 300, "b": 50, "c": 120})
	agent.settings.AutoSwitch = false
	agent.settings.SelectedID = "a"

	agent.autoSelectBestLocked("测试")

	if agent.settings.SelectedID != "a" {
		t.Fatalf("selected = %q, want a（关闭时不切）", agent.settings.SelectedID)
	}
}

// 手动锁定的节点仍可用时：自动优选不覆盖。
func TestAutoSwitchKeepsPinned(t *testing.T) {
	agent := newAutoSwitchTestAgent(t, map[string]int{"a": 300, "b": 50, "c": 120})
	agent.settings.AutoSwitch = true
	agent.settings.SelectedID = "a"
	agent.settings.PinnedID = "a"

	agent.autoSelectBestLocked("测试")

	if agent.settings.SelectedID != "a" {
		t.Fatalf("selected = %q, want a（锁定可用时保留）", agent.settings.SelectedID)
	}
	if agent.settings.PinnedID != "a" {
		t.Fatalf("pinned = %q, want a", agent.settings.PinnedID)
	}
}

// 锁定节点已不可用：解除锁定，交回自动选择最快可用。
func TestAutoSwitchFallsBackWhenPinnedDead(t *testing.T) {
	agent := newAutoSwitchTestAgent(t, map[string]int{"a": 0, "b": 50, "c": 120})
	agent.settings.AutoSwitch = true
	agent.settings.SelectedID = "a"
	agent.settings.PinnedID = "a"

	agent.autoSelectBestLocked("测试")

	if agent.settings.SelectedID != "b" {
		t.Fatalf("selected = %q, want b（锁定节点死了补位）", agent.settings.SelectedID)
	}
	if agent.settings.PinnedID != "" {
		t.Fatalf("pinned = %q, want 空（锁定解除）", agent.settings.PinnedID)
	}
}

// 冷却期内不重复切，避免在节点之间横跳。
func TestAutoSwitchCooldown(t *testing.T) {
	agent := newAutoSwitchTestAgent(t, map[string]int{"a": 0, "b": 50, "c": 120})
	agent.settings.AutoSwitch = true
	agent.settings.SelectedID = "a"
	agent.lastAutoSwitchAt = time.Now()

	agent.autoSelectBestLocked("测试")

	if agent.settings.SelectedID != "a" {
		t.Fatalf("selected = %q, want a（冷却期内不横跳）", agent.settings.SelectedID)
	}
}
