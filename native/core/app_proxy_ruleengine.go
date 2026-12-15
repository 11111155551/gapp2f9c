package core

// 规则引擎：照着 小火箭 / Clash 那一套来。
//
// 支持这几类规则，按书写顺序自上而下匹配，第一条命中就停：
//
//   DOMAIN,example.com,PROXY          精确域名
//   DOMAIN-SUFFIX,example.com,PROXY   后缀（含子域）
//   DOMAIN-KEYWORD,porn,PROXY         域名里含某段文字
//   IP-CIDR,1.2.3.0/24,DIRECT         目标 IP 段
//   GEOIP,CN,DIRECT                   按国家（目前只内置 CN）
//   MATCH,PROXY                       兜底
//
// 第三段是策略：PROXY / DIRECT / REJECT。App 内没有"拒绝"这个动作，
// REJECT 按 DIRECT 处理但照样命中，免得一条规则把后面的判断带偏。
//
// 除了用户自己写的规则，还内置了一张从公开规则集（gfw + proxy）合并来的
// 代理域名表，约 2.7 万条：这些都是国内直连打不开的站，命中就走节点，
// 不用等一次直连超时再回退。用户不用填任何东西。

import (
	"bufio"
	"bytes"
	"compress/gzip"
	_ "embed"
	"net"
	"strings"
	"sync"
)

//go:embed rules-proxy.txt.gz
var builtinProxyRules []byte

type proxyRuleAction int

const (
	proxyActionDirect proxyRuleAction = iota
	proxyActionProxy
)

type proxyRuleKind int

const (
	ruleKindDomain proxyRuleKind = iota
	ruleKindSuffix
	ruleKindKeyword
	ruleKindCIDR
	ruleKindGeoIP
	ruleKindMatch
)

type proxyRule struct {
	kind    proxyRuleKind
	value   string
	action  proxyRuleAction
	network *net.IPNet
	china   bool
}

// builtinProxyTable 内置的「走代理」域名表。
// 查询用逐级剥离标签 + map：a.b.example.com 依次查 a.b.example.com、
// b.example.com、example.com，几万条规则也不用逐条扫。
type builtinProxyTable struct {
	once   sync.Once
	exact  map[string]bool
	suffix map[string]bool
}

var builtinProxyRulesTable = &builtinProxyTable{}

func (table *builtinProxyTable) load() {
	table.once.Do(func() {
		exact := make(map[string]bool, 2048)
		suffix := make(map[string]bool, 32768)
		table.exact, table.suffix = exact, suffix
		reader, err := gzip.NewReader(bytes.NewReader(builtinProxyRules))
		if err != nil {
			return
		}
		defer func() { _ = reader.Close() }()
		scanner := bufio.NewScanner(reader)
		scanner.Buffer(make([]byte, 0, 64*1024), 1<<20)
		for scanner.Scan() {
			line := strings.ToLower(strings.TrimSpace(scanner.Text()))
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			switch {
			case strings.HasPrefix(line, "+."):
				suffix[strings.Trim(line[2:], ".")] = true
			case strings.HasPrefix(line, "*."):
				suffix[strings.Trim(line[2:], ".")] = true
			case strings.HasSuffix(line, ".*"):
				suffix[strings.TrimSuffix(line, ".*")] = true
			case strings.HasPrefix(line, "full:"):
				exact[line[5:]] = true
			case strings.HasPrefix(line, "keyword:"):
				// 内置表里没有关键词，留着兼容
				continue
			default:
				exact[strings.TrimSuffix(line, ".")] = true
			}
		}
	})
}

func (table *builtinProxyTable) match(host string) bool {
	table.load()
	if table.exact[host] || table.suffix[host] {
		return true
	}
	for {
		index := strings.IndexByte(host, '.')
		if index < 0 {
			return false
		}
		host = host[index+1:]
		if table.suffix[host] {
			return true
		}
	}
}

// parseProxyRuleText 解析用户粘贴/订阅来的规则文本。
// 既能吃 Clash 那种「DOMAIN-SUFFIX,xx.com,PROXY」，也能吃一行一个域名，
// 还能吃 yaml 里的 `- '+.xx.com'` 列表（公开规则集大多是这种）。
func parseProxyRuleText(text string) []proxyRule {
	if strings.TrimSpace(text) == "" {
		return nil
	}
	out := make([]proxyRule, 0, 64)
	scanner := bufio.NewScanner(strings.NewReader(text))
	scanner.Buffer(make([]byte, 0, 64*1024), 1<<20)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") || line == "payload:" ||
			line == "rules:" {
			continue
		}
		if strings.HasPrefix(line, "-") {
			line = strings.TrimSpace(liveTrimDash(line))
		}
		line = strings.Trim(line, "'\"")
		if line == "" {
			continue
		}
		if rule, ok := parseProxyRuleLine(line); ok {
			out = append(out, rule)
		}
	}
	return out
}

func liveTrimDash(line string) string {
	line = strings.TrimPrefix(line, "-")
	return strings.TrimSpace(strings.Trim(line, "'\""))
}

func parseProxyRuleLine(line string) (proxyRule, bool) {
	upper := strings.ToUpper(line)
	switch {
	case strings.HasPrefix(upper, "DOMAIN-SUFFIX,"):
		return proxyRuleFromParts(line, 15, ruleKindSuffix)
	case strings.HasPrefix(upper, "DOMAIN-KEYWORD,"):
		return proxyRuleFromParts(line, 16, ruleKindKeyword)
	case strings.HasPrefix(upper, "DOMAIN,"):
		return proxyRuleFromParts(line, 7, ruleKindDomain)
	case strings.HasPrefix(upper, "IP-CIDR,"), strings.HasPrefix(upper, "IP-CIDR6,"):
		offset := 8
		if strings.HasPrefix(upper, "IP-CIDR6,") {
			offset = 9
		}
		parts := strings.Split(line[offset:], ",")
		if len(parts) < 1 {
			return proxyRule{}, false
		}
		_, network, err := net.ParseCIDR(strings.TrimSpace(parts[0]))
		if err != nil {
			return proxyRule{}, false
		}
		action := proxyActionProxy
		if len(parts) >= 2 {
			action = proxyActionFromName(parts[1])
		}
		return proxyRule{kind: ruleKindCIDR, action: action, network: network}, true
	case strings.HasPrefix(upper, "GEOIP,"):
		parts := strings.Split(line[6:], ",")
		if len(parts) < 1 {
			return proxyRule{}, false
		}
		code := strings.ToUpper(strings.TrimSpace(parts[0]))
		action := proxyActionProxy
		if len(parts) >= 2 {
			action = proxyActionFromName(parts[1])
		}
		return proxyRule{kind: ruleKindGeoIP, value: code, action: action, china: code == "CN"}, true
	case strings.HasPrefix(upper, "MATCH,"):
		return proxyRule{kind: ruleKindMatch, action: proxyActionFromName(line[6:])}, true
	}
	// 裸域名 / '+.example.com'：按后缀处理，默认走代理。
	if strings.HasPrefix(line, "+.") {
		return proxyRule{kind: ruleKindSuffix, value: strings.ToLower(strings.Trim(line[2:], ".")), action: proxyActionProxy}, true
	}
	if strings.Contains(line, ",") || strings.Contains(line, " ") {
		return proxyRule{}, false
	}
	if !strings.Contains(line, ".") {
		return proxyRule{}, false
	}
	return proxyRule{kind: ruleKindSuffix, value: strings.ToLower(strings.Trim(line, ".")), action: proxyActionProxy}, true
}

func proxyRuleFromParts(line string, offset int, kind proxyRuleKind) (proxyRule, bool) {
	parts := strings.Split(line[offset:], ",")
	if len(parts) < 1 {
		return proxyRule{}, false
	}
	value := strings.ToLower(strings.TrimSpace(parts[0]))
	if value == "" {
		return proxyRule{}, false
	}
	action := proxyActionProxy
	if len(parts) >= 2 {
		action = proxyActionFromName(parts[1])
	}
	return proxyRule{kind: kind, value: value, action: action}, true
}

func proxyActionFromName(name string) proxyRuleAction {
	switch strings.ToUpper(strings.TrimSpace(name)) {
	case "DIRECT", "REJECT", "REJECT-DROP", "PASS":
		return proxyActionDirect
	default:
		return proxyActionProxy
	}
}

// matchProxyRules 按顺序匹配用户规则，返回第一条命中的动作。
func matchProxyRules(rules []proxyRule, host string, ip net.IP) (proxyRuleAction, bool) {
	for _, rule := range rules {
		switch rule.kind {
		case ruleKindDomain:
			if host == rule.value {
				return rule.action, true
			}
		case ruleKindSuffix:
			if host == rule.value || strings.HasSuffix(host, "."+rule.value) {
				return rule.action, true
			}
		case ruleKindKeyword:
			if strings.Contains(host, rule.value) {
				return rule.action, true
			}
		case ruleKindCIDR:
			if ip != nil && rule.network != nil && rule.network.Contains(ip) {
				return rule.action, true
			}
		case ruleKindGeoIP:
			if ip != nil && rule.china == geoipIsChina(ip) {
				return rule.action, true
			}
		case ruleKindMatch:
			return rule.action, true
		}
	}
	return proxyActionDirect, false
}