package core

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"path"
	"slices"
	"strings"
	"time"
)

type nativeSystemProxy struct {
	HTTP   string   `json:"http"`
	HTTPS  string   `json:"https"`
	SOCKS  string   `json:"socks"`
	Bypass []string `json:"bypass"`
	PAC    bool     `json:"pac"`
	PACURL string   `json:"-"`
}

// proxyAddress 把系统里那种裸的 host:port 补成可用的代理地址。
//
// iOS 的 CFNetworkCopySystemProxySettings 只会给出 "127.0.0.1:1082" 这种
// 形式，没有协议头；直接丢给 url.Parse 会被解析成一团乱码，内核就当没有
// 代理，模块请求全部直连——表现就是墙外站点一律 read reset。
func proxyAddress(address string, socks bool) (*url.URL, error) {
	address = strings.TrimSpace(address)
	if address == "" {
		return nil, nil
	}
	if !strings.Contains(address, "://") {
		scheme := "http://"
		if socks {
			scheme = "socks5://"
		}
		address = scheme + address
	}
	return url.Parse(address)
}

func (router *proxyRouter) resolveSystem(request *http.Request) (*url.URL, error) {
	system := router.systemSettings()
	if system.PACURL != "" {
		address, err := platformPACProxy(system.PACURL, request.URL)
		if err == nil {
			return address, nil
		}
		router.reportPACFailure(request.URL.Hostname(), err)
	}
	return system.resolve(request)
}

func (router *proxyRouter) reportPACFailure(host string, err error) {
	message := err.Error()
	router.mu.Lock()
	if router.pacFailures == nil || len(router.pacFailures) >= 64 {
		router.pacFailures = map[string]time.Time{}
	}
	last, seen := router.pacFailures[message]
	if seen && time.Since(last) < 5*time.Minute {
		router.mu.Unlock()
		return
	}
	router.pacFailures[message] = time.Now()
	record := router.record
	router.mu.Unlock()
	if record != nil {
		record(diagnosticEvent{Event: "proxy.pac_failed", Level: "warning", Host: host,
			Message: "自动代理脚本解析失败，已改用系统静态代理、环境变量或直连：" + message})
	}
}

func (proxy nativeSystemProxy) resolve(request *http.Request) (*url.URL, error) {
	host := strings.ToLower(request.URL.Hostname())
	for _, exception := range proxy.Bypass {
		exception = strings.ToLower(strings.TrimSpace(exception))
		if exception == "<local>" && !strings.Contains(host, ".") && net.ParseIP(host) == nil {
			return nil, nil
		}
		if matched, _ := path.Match(exception, host); exception != "" && matched {
			return nil, nil
		}
	}
	address := proxy.HTTP
	if request.URL.Scheme == "https" {
		address = proxy.HTTPS
	}
	// 小火箭这类工具通常只写一条 HTTP 代理，HTTPS 槽位是空的；此时不能
	// 直接放弃，否则 https 请求会掉到直连（被墙站点全部连不上）。逐级回退。
	socks := false
	if address == "" {
		address = proxy.HTTP
	}
	if address == "" {
		address = proxy.HTTPS
	}
	if address == "" {
		address, socks = proxy.SOCKS, true
	}
	if address == "" {
		if proxy.PAC && proxy.PACURL == "" {
			return nil, errors.New("系统使用自动代理脚本，请在网络设置中配置手动代理或选择直连")
		}
		return http.ProxyFromEnvironment(request)
	}
	return proxyAddress(address, socks)
}

func (router *proxyRouter) systemSettings() nativeSystemProxy {
	router.mu.Lock()
	defer router.mu.Unlock()
	if !router.systemOverride && time.Since(router.systemRead) > 30*time.Second {
		router.system = platformSystemProxy()
		router.systemRead = time.Now()
	}
	return router.system
}

func (router *proxyRouter) resetCache() {
	router.mu.Lock()
	router.systemRead = time.Time{}
	router.pacFailures = nil
	router.mu.Unlock()
}

func (engine *nativeEngine) updateSystemProxy(proxy nativeSystemProxy) error {
	proxy.HTTP, proxy.HTTPS, proxy.SOCKS = strings.TrimSpace(proxy.HTTP),
		strings.TrimSpace(proxy.HTTPS), strings.TrimSpace(proxy.SOCKS)
	for _, entry := range []struct {
		address string
		socks   bool
	}{{proxy.HTTP, false}, {proxy.HTTPS, false}, {proxy.SOCKS, true}} {
		if entry.address == "" {
			continue
		}
		parsed, err := proxyAddress(entry.address, entry.socks)
		if err != nil || parsed == nil || parsed.Host == "" {
			return fmt.Errorf("系统代理地址无效：%s", entry.address)
		}
		settings := defaultResourceSettings()
		settings.ProxyMode, settings.ProxyURL = "manual", parsed.String()
		if err := settings.validate(); err != nil {
			return err
		}
	}
	if len(proxy.Bypass) > 1000 {
		return errors.New("系统代理排除列表过长")
	}
	router := engine.downloader.proxyRouter
	router.mu.Lock()
	if router.systemOverride && router.system.HTTP == proxy.HTTP && router.system.HTTPS == proxy.HTTPS &&
		router.system.SOCKS == proxy.SOCKS &&
		router.system.PAC == proxy.PAC && slices.Equal(router.system.Bypass, proxy.Bypass) {
		router.mu.Unlock()
		return nil
	}
	router.system, router.systemOverride = proxy, true
	router.mu.Unlock()
	engine.resetNetwork()
	return nil
}
