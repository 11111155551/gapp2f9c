package core

import (
	"net"
	"testing"
)

// 首选端口被占用时，内核应当让位到后续端口监听，但**不改写**用户的首选端口，
// 否则「代理地址」会被静默改成 31602、下次启动又往后挪一格。
func TestListenAgentPortFallsBackWithoutRewritingPreferred(t *testing.T) {
	blocker, err := net.Listen("tcp", "127.0.0.1:31600")
	if err != nil {
		t.Skipf("31600 已被本机其它进程占用，跳过：%v", err)
	}
	defer blocker.Close()

	listener, port, err := listenAgentPort(31600)
	if err != nil || listener == nil {
		t.Fatalf("让位监听失败：%v", err)
	}
	defer listener.Close()
	if port == 31600 {
		t.Fatalf("31600 已被占用，实际端口不应仍是 %d", port)
	}
	if port != 31601 {
		t.Fatalf("应让位到下一格 31601，实际 %d", port)
	}
}

// 首选端口空闲时应当原样用它，方便用户按习惯填 31600。
func TestListenAgentPortKeepsPreferredWhenFree(t *testing.T) {
	listener, port, err := listenAgentPort(31600)
	if err != nil || listener == nil {
		t.Skipf("31600 不可用，跳过：%v", err)
	}
	defer listener.Close()
	if port != 31600 {
		t.Fatalf("端口空闲时应沿用 31600，实际 %d", port)
	}
}

// 界面显示与探活都读 activePortLocked：运行时用实际端口，停着时回落到首选端口。
func TestActivePortLockedUsesActualWhenRunning(t *testing.T) {
	agent := &proxyAgent{settings: proxyAgentSettings{Port: 31600}}
	if got := agent.activePortLocked(); got != 31600 {
		t.Fatalf("未运行时应回落到首选端口 31600，实际 %d", got)
	}
	agent.running = true
	agent.port = 31602
	if got := agent.activePortLocked(); got != 31602 {
		t.Fatalf("运行时应使用实际端口 31602，实际 %d", got)
	}
	if agent.settings.Port != 31600 {
		t.Fatalf("首选端口不应被运行状态改写，实际 %d", agent.settings.Port)
	}
}

// 日志时戳按东八区打，避免 iOS 上 time.Now() 是 UTC 导致「日志一直停在凌晨」。
func TestProxyLogStampIsBeijingTime(t *testing.T) {
	stamp := proxyLogStamp()
	if len(stamp) != len("15:04:05") {
		t.Fatalf("日志时戳格式异常：%q", stamp)
	}
	if proxyLogClock.String() != "CST" {
		t.Fatalf("日志时区应为 CST，实际 %s", proxyLogClock.String())
	}
}
