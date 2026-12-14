package core

import (
	"net/url"
	"strings"
	"sync"
)

// moduleCookieJar 保存从内嵌浏览器拿回来的站点 Cookie（含 httpOnly 的
// cf_clearance、登录会话），模块 host.fetch 时自动补进请求头。
//
// 为什么要这一层：模块的 host.fetch 只带它自己拼的 Cookie，浏览器里
// 过完 Cloudflare 人机验证得到的 cf_clearance 模块根本看不到，于是
// 抓取照样被挡。这里按域名存住浏览器 Cookie，并在发请求时合并进
// Cookie 头，模块代码一行不用改。
type moduleCookieJar struct {
	mu      sync.RWMutex
	entries map[string]string
}

var sharedModuleCookies = &moduleCookieJar{entries: map[string]string{}}

// cookieHost 把 URL 或裸域名归一成小写主机名（去掉协议、路径、端口、前导点）。
func cookieHost(raw string) string {
	host := strings.ToLower(strings.TrimSpace(raw))
	if host == "" {
		return ""
	}
	if strings.Contains(host, "://") {
		if parsed, err := url.Parse(host); err == nil && parsed.Host != "" {
			host = parsed.Host
		}
	}
	if index := strings.IndexAny(host, "/?#"); index >= 0 {
		host = host[:index]
	}
	if index := strings.LastIndex(host, ":"); index > 0 {
		port := host[index+1:]
		numeric := port != ""
		for _, char := range port {
			if char < '0' || char > '9' {
				numeric = false
				break
			}
		}
		if numeric {
			host = host[:index]
		}
	}
	return strings.Trim(strings.TrimSpace(host), ".")
}

func (jar *moduleCookieJar) replace(entries map[string]string) {
	next := make(map[string]string, len(entries))
	for host, cookies := range entries {
		key := cookieHost(host)
		value := strings.TrimSpace(cookies)
		if key == "" || value == "" {
			continue
		}
		next[key] = value
	}
	jar.mu.Lock()
	jar.entries = next
	jar.mu.Unlock()
}

func (jar *moduleCookieJar) set(host, cookies string) {
	key := cookieHost(host)
	value := strings.TrimSpace(cookies)
	jar.mu.Lock()
	defer jar.mu.Unlock()
	if key == "" || value == "" {
		return
	}
	if jar.entries == nil {
		jar.entries = map[string]string{}
	}
	jar.entries[key] = value
}

func (jar *moduleCookieJar) snapshot() map[string]string {
	jar.mu.RLock()
	defer jar.mu.RUnlock()
	out := make(map[string]string, len(jar.entries))
	for key, value := range jar.entries {
		out[key] = value
	}
	return out
}

// cookiesFor 按域名查 Cookie：先精确匹配，再逐级去掉前面的标签
// （a.b.example.com → b.example.com → example.com），和浏览器的域匹配一致。
func (jar *moduleCookieJar) cookiesFor(rawURL string) string {
	host := cookieHost(rawURL)
	if host == "" {
		return ""
	}
	jar.mu.RLock()
	defer jar.mu.RUnlock()
	for {
		if cookies, found := jar.entries[host]; found && cookies != "" {
			return cookies
		}
		index := strings.Index(host, ".")
		if index < 0 {
			return ""
		}
		host = host[index+1:]
	}
}

// mergeCookieHeaders 以 existing 为准，把 extra 里缺的键补上。
func mergeCookieHeaders(existing, extra string) string {
	base := strings.TrimSpace(existing)
	addition := strings.TrimSpace(extra)
	if addition == "" {
		return base
	}
	if base == "" {
		return addition
	}
	seen := make(map[string]bool, 16)
	for _, part := range strings.Split(base, ";") {
		name, _, found := strings.Cut(strings.TrimSpace(part), "=")
		if found {
			seen[strings.TrimSpace(name)] = true
		}
	}
	appended := make([]string, 0, 8)
	for _, part := range strings.Split(addition, ";") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		name, _, found := strings.Cut(part, "=")
		if !found {
			continue
		}
		name = strings.TrimSpace(name)
		if name == "" || seen[name] {
			continue
		}
		seen[name] = true
		appended = append(appended, part)
	}
	if len(appended) == 0 {
		return base
	}
	if !strings.HasSuffix(base, ";") {
		base += ";"
	}
	return base + " " + strings.Join(appended, "; ")
}

// moduleCookieHeader 返回这次请求实际应该带的 Cookie 头。
func moduleCookieHeader(rawURL, existing string) string {
	return mergeCookieHeaders(existing, sharedModuleCookies.cookiesFor(rawURL))
}

// headerCookie 取 header 里的 Cookie（键名大小写不敏感）。
func headerCookie(header map[string]string) (string, string) {
	for key := range header {
		if strings.EqualFold(key, "cookie") {
			return key, header[key]
		}
	}
	return "", ""
}

// ---- 验证时用的 UA ----
//
// Cloudflare 的 cf_clearance 是跟「UA + IP」绑定的：内嵌浏览器过关时用的是
// 一套 UA，模块的 host.fetch 再用另一套 UA 发请求，这个 cookie 直接作废，
// 表现出来就是「验证页明明写着已验证，视频那里还是让我去验证」。
// 这里按域名记住验证时的 UA，请求带 jar 的 Cookie 时一并把 UA 对齐。

type moduleUserAgentJar struct {
	mu      sync.RWMutex
	entries map[string]string
}

var sharedModuleUserAgents = &moduleUserAgentJar{entries: map[string]string{}}

func (jar *moduleUserAgentJar) replace(entries map[string]string) {
	next := make(map[string]string, len(entries))
	for host, ua := range entries {
		key := cookieHost(host)
		value := strings.TrimSpace(ua)
		if key == "" || value == "" {
			continue
		}
		next[key] = value
	}
	jar.mu.Lock()
	jar.entries = next
	jar.mu.Unlock()
}

func (jar *moduleUserAgentJar) snapshot() map[string]string {
	jar.mu.RLock()
	defer jar.mu.RUnlock()
	out := make(map[string]string, len(jar.entries))
	for key, value := range jar.entries {
		out[key] = value
	}
	return out
}

// userAgentFor 与 cookiesFor 同规则：先精确，再逐级去掉前面的标签。
func (jar *moduleUserAgentJar) userAgentFor(rawURL string) string {
	host := cookieHost(rawURL)
	if host == "" {
		return ""
	}
	jar.mu.RLock()
	defer jar.mu.RUnlock()
	for {
		if ua, found := jar.entries[host]; found && ua != "" {
			return ua
		}
		index := strings.Index(host, ".")
		if index < 0 {
			return ""
		}
		host = host[index+1:]
	}
}
