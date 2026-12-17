package core

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

type nativeResourceSettings struct {
	ProxyMode           string `json:"proxyMode"`
	ProxyURL            string `json:"proxyUrl"`
	CatalogConcurrency  int    `json:"catalogConcurrency"`
	DownloadConcurrency int    `json:"downloadConcurrency"`
	DownloadBySource    bool   `json:"downloadBySource"`
	FilterHLSAds        bool   `json:"filterHlsAds"`
	Warning             string `json:"warning,omitempty"`
	SystemProxyStatus   string `json:"systemProxyStatus,omitempty"`

	SourceProxies map[string]nativeSourceProxy `json:"sourceProxies,omitempty"`
}

type nativeSourceProxy struct {
	Mode string `json:"mode"`
	URL  string `json:"url,omitempty"`
}

func defaultResourceSettings() nativeResourceSettings {
	return nativeResourceSettings{
		ProxyMode:           "auto",
		CatalogConcurrency:  6,
		DownloadConcurrency: 4,
		FilterHLSAds:        true,
	}
}

func (settings nativeResourceSettings) validate() error {
	if settings.CatalogConcurrency < 1 || settings.CatalogConcurrency > 6 ||
		settings.DownloadConcurrency < 1 || settings.DownloadConcurrency > 6 {
		return errors.New("并发应为 1 至 6")
	}
	if err := validateProxy(settings.ProxyMode, settings.ProxyURL); err != nil {
		return err
	}
	if len(settings.SourceProxies) > 200 {
		return errors.New("站源代理设置过多")
	}
	for group, proxy := range settings.SourceProxies {
		if group == "" || len(group) > 64 {
			return errors.New("站源代理设置无效")
		}
		if err := validateProxy(proxy.Mode, proxy.URL); err != nil {
			return err
		}
	}
	return nil
}

func validateProxy(mode, address string) error {
	if mode != "auto" && mode != "direct" && mode != "manual" && mode != "mihomo" {
		return errors.New("代理模式无效")
	}
	if mode == "manual" || address != "" {
		address = strings.TrimSpace(address)
		if len(address) > 2048 {
			return errors.New("代理地址过长")
		}
		// 裸 host:port / host 先补 http:// 再校验，避免用户粘贴「127.0.0.1:31600」
		// 这种没协议头的地址被判无效。
		parsed, err := proxyAddress(address, false)
		if err != nil || parsed == nil || parsed.Hostname() == "" || parsed.Fragment != "" || parsed.RawQuery != "" ||
			(parsed.Path != "" && parsed.Path != "/") ||
			(parsed.Scheme != "http" && parsed.Scheme != "https" && parsed.Scheme != "socks5" && parsed.Scheme != "socks5h") {
			return errors.New("请输入有效的 HTTP、HTTPS 或 SOCKS5 代理地址")
		}
		if port := parsed.Port(); port != "" {
			number, err := strconv.Atoi(port)
			if err != nil || number < 1 || number > 65535 {
				return errors.New("代理端口无效")
			}
		}
	}
	return nil
}

type proxyRoute struct {
	mode   string
	manual *url.URL
}

type proxySourceKey struct{}

func withProxySource(ctx context.Context, source string) context.Context {
	return context.WithValue(ctx, proxySourceKey{}, source)
}

func proxyGroup(source string) string {
	source = canonicalProviderSource(source)
	if descriptor, ok := registeredDescriptor(source); ok && descriptor.Group != "" {
		return descriptor.Group
	}
	return source
}

type proxyRouter struct {
	mihomo         func() (*url.URL, error)
	mu             sync.RWMutex
	mode           string
	manual         *url.URL
	sources        map[string]proxyRoute
	system         nativeSystemProxy
	systemRead     time.Time
	systemOverride bool
	record         func(diagnosticEvent)
	pacFailures    map[string]time.Time

	// 本地手动代理（App 内代理 127.0.0.1:<port>）的探活缓存：
	// 代理进程没起来时端口是拒绝连接的，继续把请求往那儿送只会让
	// 所有站源一起报 connection refused，不如当场回退直连。
	probeMu    sync.Mutex
	probeHost  string
	probeAlive bool
	probeAt    time.Time

	// 路由出口事件节流：每个 host 10 秒内只记一条，避免逐请求刷屏。
	routeThrottle map[string]time.Time
}

// recordRoute 记录一条路由出口诊断事件（节流后落原生诊断日志）。
func (router *proxyRouter) recordRoute(level, host, message string) {
	if router.record == nil {
		return
	}
	now := time.Now()
	router.mu.Lock()
	if router.routeThrottle == nil {
		router.routeThrottle = map[string]time.Time{}
	}
	if last, ok := router.routeThrottle[host]; ok && now.Sub(last) < 10*time.Second {
		router.mu.Unlock()
		return
	}
	router.routeThrottle[host] = now
	router.mu.Unlock()
	router.record(diagnosticEvent{
		Level: level, Event: "proxy.route", Host: host, Message: message,
	})
}

func (router *proxyRouter) proxy(request *http.Request) (*url.URL, error) {
	if request.URL.Hostname() == "127.0.0.1" || request.URL.Hostname() == "localhost" || request.URL.Hostname() == "::1" {
		return nil, nil
	}
	group := ""
	if source, _ := request.Context().Value(proxySourceKey{}).(string); source != "" {
		group = proxyGroup(source)
	}
	router.mu.RLock()
	mode, manual := router.mode, router.manual
	if route, ok := router.sources[group]; ok {
		mode, manual = route.mode, route.manual
	}
	router.mu.RUnlock()
	switch mode {
	case "direct":
		return nil, nil
	case "manual":
		if manual != nil && isAppProxyAddress(manual.Hostname(), manual.Port()) &&
			!router.localProxyAlive(manual.Host) {
			// App 内代理没在监听（通常是重启后没自启）：这一条请求回退直连，
			// 别让整个站源跟着一起挂。
			router.recordRoute("warning", request.URL.Hostname(),
				"本地代理 "+manual.Host+" 未监听，回退直连")
			return nil, nil
		}
		if manual != nil {
			router.recordRoute("info", request.URL.Hostname(), "走本地代理 "+manual.Host)
		}
		return manual, nil
	case "mihomo":
		router.mu.RLock()
		resolve := router.mihomo
		router.mu.RUnlock()
		if resolve == nil {
			return nil, errors.New("mihomo 内核未就绪")
		}
		return resolve()
	}
	return router.resolveSystem(request)
}

func (engine *nativeEngine) loadResourceSettings() {
	settings := defaultResourceSettings()
	file := filepath.Join(engine.directory, "resource-settings.json")
	info, err := os.Stat(file)
	if err == nil {
		stored := defaultResourceSettings()
		if info.Mode().IsRegular() && info.Size() <= 1<<20 {
			if data, readErr := os.ReadFile(file); readErr == nil && json.Unmarshal(data, &stored) == nil && stored.validate() == nil {
				settings = stored
			} else {
				settings.Warning = "网络与下载设置无法读取，已使用默认值，请重新保存设置"
			}
		} else {
			settings.Warning = "网络与下载设置无效，已使用默认值，请重新保存设置"
		}
	} else if !os.IsNotExist(err) {
		settings.Warning = "网络与下载设置无法读取，已使用默认值，请重新保存设置"
	}
	engine.settings = settings
	engine.applyResourceSettings(settings)
}

func (engine *nativeEngine) resourceSettings() nativeResourceSettings {
	engine.settingsMu.Lock()
	defer engine.settingsMu.Unlock()
	if engine.settings.ProxyMode == "" {
		return defaultResourceSettings()
	}
	settings := engine.settings
	system := engine.downloader.proxyRouter.systemSettings()
	settings.SystemProxyStatus = "自动读取系统静态代理及环境变量"
	if system.PACURL != "" {
		settings.SystemProxyStatus = "系统配置了自动代理脚本，按脚本结果选择代理；脚本取不到结果时改用系统静态代理或环境变量"
	} else if system.PAC && system.HTTP == "" && system.HTTPS == "" {
		settings.SystemProxyStatus = "检测到系统自动代理脚本；请配置手动代理或选择直连"
	} else if system.HTTP != "" || system.HTTPS != "" {
		settings.SystemProxyStatus = "已读取系统静态代理"
	}
	return settings
}

func (engine *nativeEngine) applyResourceSettings(settings nativeResourceSettings) {
	router := engine.downloader.proxyRouter
	manual, _ := proxyAddress(settings.ProxyURL, false)
	sources := make(map[string]proxyRoute, len(settings.SourceProxies))
	for group, proxy := range settings.SourceProxies {
		address, _ := proxyAddress(proxy.URL, false)
		sources[group] = proxyRoute{mode: proxy.Mode, manual: address}
	}
	router.mu.Lock()
	router.mode, router.manual, router.sources = settings.ProxyMode, manual, sources
	router.mu.Unlock()
	limiter := engine.downloader.limiter
	limiter.mu.Lock()
	limiter.concurrency = settings.CatalogConcurrency
	limiter.notifyLocked()
	limiter.mu.Unlock()
	engine.downloader.disableHLSAdFilter.Store(!settings.FilterHLSAds)
	if engine.downloads != nil {
		engine.downloads.mu.Lock()
		engine.downloads.concurrency = settings.DownloadConcurrency
		engine.downloads.bySource = settings.DownloadBySource
		engine.downloads.scheduleLocked()
		engine.downloads.mu.Unlock()
	}
}

func (engine *nativeEngine) saveResourceSettings(settings nativeResourceSettings) (nativeResourceSettings, error) {
	settings.ProxyURL = strings.TrimSpace(settings.ProxyURL)
	for group, proxy := range settings.SourceProxies {
		proxy.URL = strings.TrimSpace(proxy.URL)
		settings.SourceProxies[group] = proxy
	}
	settings.Warning = ""
	settings.SystemProxyStatus = ""
	if err := settings.validate(); err != nil {
		return nativeResourceSettings{}, err
	}
	engine.settingsMu.Lock()
	defer engine.settingsMu.Unlock()
	data, err := json.Marshal(settings)
	if err == nil {
		err = nativeDownloadWrite(filepath.Join(engine.directory, "resource-settings.json"), data)
	}
	if err != nil {
		return nativeResourceSettings{}, errors.New("未能保存网络与下载设置，原设置保持不变")
	}
	engine.settings = settings
	engine.applyResourceSettings(settings)
	engine.resetNetwork()
	return settings, nil
}

// isLocalProxyHost 判断手动代理是不是指向本机。
func isLocalProxyHost(host string) bool {
	switch host {
	case "127.0.0.1", "localhost", "::1":
		return true
	}
	return false
}

// isAppProxyAddress 判断这个手动代理地址是不是「App 内代理」自己起的端口。
// 只对这一段做探活回退：用户手动填的 127.0.0.1:1080 之类（别的客户端）
// 必须原样交给它，不能因为这边连不上就当成直连。
func isAppProxyAddress(host, port string) bool {
	if !isLocalProxyHost(host) {
		return false
	}
	number, err := strconv.Atoi(port)
	if err != nil {
		return false
	}
	// App 内代理从 31600 起，端口被占时最多往后挪 16 个。
	return number >= proxyAgentDefaultPort && number <= proxyAgentDefaultPort+16
}

// localProxyAlive 探测本地代理端口是否真的在监听，结果缓存 2 秒，
// 免得每个请求都建一次探测连接。
func (router *proxyRouter) localProxyAlive(address string) bool {
	router.probeMu.Lock()
	defer router.probeMu.Unlock()
	if router.probeHost == address && time.Since(router.probeAt) < 2*time.Second {
		return router.probeAlive
	}
	conn, err := net.DialTimeout("tcp", address, 150*time.Millisecond)
	alive := err == nil
	if conn != nil {
		_ = conn.Close()
	}
	router.probeHost, router.probeAlive, router.probeAt = address, alive, time.Now()
	return alive
}
