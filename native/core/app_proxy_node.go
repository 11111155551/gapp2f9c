package core

// App 内代理：节点模型与订阅解析。
//
// 定位与 mihomo 子进程方案不同：iOS 沙盒不允许执行下载的内核二进制，
// 因此这里把必要的出站协议直接编译进核心，进程内起一个本地混合端口
// （SOCKS5 + HTTP），再由 proxyRouter 把 App 内请求指过去。
// 支持 vless（tcp/ws，tls/none）、trojan（tcp/ws）、ss（AEAD）。
// vmess、hysteria2、reality、vision、plugin 等暂不支持，解析时保留条目
// 并标注原因，界面上灰显，不静默直连。

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"
)

type proxyNode struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Type        string `json:"type"`
	Server      string `json:"server"`
	Port        int    `json:"port"`
	UUID        string `json:"uuid,omitempty"`
	Password    string `json:"password,omitempty"`
	Cipher      string `json:"cipher,omitempty"`
	Security    string `json:"security,omitempty"`
	Network     string `json:"network,omitempty"`
	Host        string `json:"host,omitempty"`
	Path        string `json:"path,omitempty"`
	SNI         string `json:"sni,omitempty"`
	Flow        string `json:"flow,omitempty"`
	// Vision 标记 flow=xtls-rprx-vision 的节点。这类节点要求客户端实现
	// xtls 流控，本机只做普通 VLESS，连上后服务端会直接断开（日志里的 EOF）。
	Vision bool `json:"vision,omitempty"`
	PublicKey   string `json:"publicKey,omitempty"` // REALITY 服务端公钥（pbk）
	ShortID     string `json:"shortId,omitempty"`   // REALITY shortId（sid）
	Fingerprint string `json:"fingerprint,omitempty"`
	Insecure    bool   `json:"insecure,omitempty"`
	PinSHA256   string `json:"pinSha256,omitempty"` // Hysteria2 证书指纹
	Obfs        string `json:"obfs,omitempty"`      // Hysteria2 混淆类型
	ObfsParam   string `json:"obfsParam,omitempty"`
	UpMbps      int    `json:"upMbps,omitempty"`
	DownMbps    int    `json:"downMbps,omitempty"`
	// PortMin/PortMax 为 Hysteria2 端口跳跃区间（mport=35000-39000）。
	// 非零时客户端在区间内选 UDP 端口，绕过运营商对单一 UDP 端口的 QoS。
	PortMin     int    `json:"portMin,omitempty"`
	PortMax     int    `json:"portMax,omitempty"`
	Unsupported string `json:"unsupported,omitempty"`
}

func (node proxyNode) supported() bool { return node.Unsupported == "" }

func (node proxyNode) address() string {
	return net.JoinHostPort(node.Server, strconv.Itoa(node.Port))
}

func (node proxyNode) displayName() string {
	name := strings.TrimSpace(node.Name)
	if name == "" {
		name = node.Server + ":" + strconv.Itoa(node.Port)
	}
	if node.Unsupported != "" {
		return name + "（" + node.Unsupported + "）"
	}
	return name
}

func proxyNodeID(node proxyNode) string {
	seed := node.Type + "|" + node.Server + "|" + strconv.Itoa(node.Port) + "|" +
		node.UUID + node.Password + "|" + node.Network + "|" + node.Path + "|" + node.Security
	sum := sha256.Sum256([]byte(seed))
	return hex.EncodeToString(sum[:5])
}

// parseProxySubscription 解析分享链接订阅：Base64 整块或逐行 URI。
// 同时容忍 Clash 配置里的 flow 风格 proxies 行（- {name: a, type: ss, ...}）。
func parseProxySubscription(raw string) ([]proxyNode, error) {
	text := strings.TrimSpace(raw)
	if text == "" {
		return nil, errors.New("订阅内容为空")
	}
	if strings.Contains(text, "://") {
		return parseProxyLines(text)
	}
	decoded, err := decodeSubscriptionBase64(text)
	if err != nil {
		return nil, errors.New("订阅内容不是可识别的代理列表")
	}
	if strings.Contains(decoded, "://") {
		return parseProxyLines(decoded)
	}
	return parseClashLite(decoded)
}

func decodeSubscriptionBase64(text string) (string, error) {
	compact := strings.Map(func(r rune) rune {
		if r == '\n' || r == '\r' || r == ' ' || r == '\t' {
			return -1
		}
		return r
	}, text)
	candidates := []*base64.Encoding{
		base64.StdEncoding, base64.RawStdEncoding,
		base64.URLEncoding, base64.RawURLEncoding,
	}
	for _, encoding := range candidates {
		if data, err := encoding.DecodeString(compact); err == nil && len(data) > 0 {
			return string(data), nil
		}
	}
	return "", errors.New("不是 base64")
}

// proxyInfoOnlyNode 判断这条「节点」其实只是机场的公告/流量信息行。
func proxyInfoOnlyNode(node proxyNode) bool {
	if node.Port <= 0 {
		return true
	}
	name := node.Name
	if name == "" {
		return false
	}
	for _, keyword := range []string{"剩余流量", "到期", "过期", "官网", "套餐", "重置", "恢复", "客服", "公告", "流量"} {
		if strings.Contains(name, keyword) {
			return true
		}
	}
	return false
}

func parseProxyLines(text string) ([]proxyNode, error) {
	nodes := make([]proxyNode, 0, 64)
	seen := map[string]bool{}
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") || !strings.Contains(line, "://") {
			continue
		}
		node, err := parseProxyURI(line)
		if err != nil {
			continue
		}
		// 机场习惯把「剩余流量 / 到期时间 / 官网」做成一条假节点塞在订阅里，
		// 它指向的地址根本不是可用出入口，混进列表只会让人以为节点坏了。
		if proxyInfoOnlyNode(node) {
			continue
		}
		if node.ID == "" {
			continue
		}
		if seen[node.ID] {
			continue
		}
		seen[node.ID] = true
		nodes = append(nodes, node)
	}
	if len(nodes) == 0 {
		return nil, errors.New("订阅里没有可识别的节点")
	}
	return nodes, nil
}

func parseProxyURI(uri string) (proxyNode, error) {
	scheme := strings.ToLower(uri[:strings.Index(uri, "://")])
	switch scheme {
	case "vless":
		return parseVLESS(uri)
	case "trojan":
		return parseTrojan(uri)
	case "ss":
		return parseShadowsocks(uri)
	case "hysteria2", "hy2":
		return parseHysteria2(uri)
	case "vmess", "hysteria", "tuic", "ssr", "socks", "trojan-go", "anytls":
		return parseRestrained(uri, scheme)
	default:
		return proxyNode{}, errors.New("不支持的协议")
	}
}

func parseRestrained(uri, scheme string) (proxyNode, error) {
	reason := map[string]string{
		"vmess":     "VMess 暂不支持",
		"hysteria2": "Hysteria2 暂不支持",
		"hy2":       "Hysteria2 暂不支持",
		"hysteria":  "Hysteria 暂不支持",
		"tuic":      "TUIC 暂不支持",
		"ssr":       "SSR 暂不支持",
		"socks":     "SOCKS 节点暂不支持",
		"trojan-go": "Trojan-Go 暂不支持",
		"anytls":    "AnyTLS 暂不支持",
	}[scheme]
	node := proxyNode{Type: scheme, Unsupported: reason, Security: "tls"}
	rest := uri[strings.Index(uri, "://")+3:]
	rest, fragment := splitFragment(rest)
	node.Name = decodeURIComponent(fragment)
	if scheme == "vmess" {
		// vmess 分享链接是 base64 JSON，尽量取出服务端信息，便于列表展示。
		if data, err := decodeSubscriptionBase64(rest); err == nil {
			var payload struct {
				PS   string `json:"ps"`
				Add  string `json:"add"`
				Port any    `json:"port"`
			}
			if json.Unmarshal([]byte(data), &payload) == nil {
				if payload.PS != "" {
					node.Name = payload.PS
				}
				node.Server = strings.TrimSpace(payload.Add)
				node.Port = proxyIntValue(payload.Port)
			}
		}
	} else if at := strings.LastIndex(rest, "@"); at >= 0 {
		node.Password = rest[:at]
		if host, port, err := splitHostPortLoose(rest[at+1:]); err == nil {
			node.Server, node.Port = host, port
		}
	}
	if node.Server == "" {
		return proxyNode{}, errors.New("节点地址无效")
	}
	node.ID = proxyNodeID(node)
	return node, nil
}

// parseHysteria2 解析 hysteria2:// 分享链接。
// 形如 hysteria2://<auth>@host:port/?insecure=0&sni=...&pinSHA256=...#备注
func parseHysteria2(uri string) (proxyNode, error) {
	parsed, err := url.Parse(uri)
	if err != nil || parsed.Hostname() == "" {
		return proxyNode{}, errors.New("hysteria2 链接无效")
	}
	query := parsed.Query()
	node := proxyNode{
		Type:      "hysteria2",
		Name:      decodeURIComponent(parsed.Fragment),
		Server:    parsed.Hostname(),
		Port:      proxyPortOf(parsed),
		Security:  "tls",
		SNI:       query.Get("sni"),
		Insecure:  proxyBoolValue(query.Get("insecure")),
		PinSHA256: strings.TrimSpace(query.Get("pinSHA256")),
		Obfs:      strings.ToLower(strings.TrimSpace(query.Get("obfs"))),
		ObfsParam: query.Get("obfs-password"),
		UpMbps:    proxyIntString(query.Get("upmbps")),
		DownMbps:  proxyIntString(query.Get("downmbps")),
	}
	if parsed.User != nil {
		if password, ok := parsed.User.Password(); ok {
			node.Password = password
		} else {
			node.Password = parsed.User.Username()
		}
	}
	// 端口跳跃：mport=35000-39000，保留整个区间；客户端在区间内选 UDP 端口。
	if mport := strings.TrimSpace(query.Get("mport")); mport != "" {
		segment := strings.Split(mport, ",")[0]
		edges := strings.Split(segment, "-")
		if first := proxyIntString(strings.TrimSpace(edges[0])); first > 0 {
			node.Port = first
			node.PortMin = first
		}
		if len(edges) > 1 {
			if last := proxyIntString(strings.TrimSpace(edges[1])); last > 0 {
				node.PortMax = last
			}
		}
	}
	if node.Password == "" {
		return proxyNode{}, errors.New("hysteria2 缺少密码")
	}
	if node.Port <= 0 {
		return proxyNode{}, errors.New("hysteria2 端口无效")
	}
	if node.Obfs != "" && node.Obfs != "none" {
		node.Unsupported = "Hysteria2 混淆暂不支持"
	}
	if strings.TrimSpace(node.Name) == "" {
		node.Name = "HY2 " + net.JoinHostPort(node.Server, strconv.Itoa(node.Port))
	}
	node.ID = proxyNodeID(node)
	return node, nil
}

func proxyBoolValue(text string) bool {
	switch strings.ToLower(strings.TrimSpace(text)) {
	case "1", "true", "yes", "on":
		return true
	}
	return false
}

func networkParam(query url.Values) string {
	if v := strings.TrimSpace(query.Get("type")); v != "" {
		return v
	}
	return strings.TrimSpace(query.Get("network"))
}

// firstQuery 按别名顺序取第一个非空查询参数，兼容不同订阅器的命名差异。
func firstQuery(query url.Values, keys ...string) string {
	for _, key := range keys {
		if value := strings.TrimSpace(query.Get(key)); value != "" {
			return value
		}
	}
	return ""
}

func parseVLESS(uri string) (proxyNode, error) {
	parsed, err := url.Parse(uri)
	if err != nil || parsed.Hostname() == "" {
		return proxyNode{}, errors.New("vless 链接无效")
	}
	query := parsed.Query()

	// 备注：标准放在 #fragment；部分订阅器放在 remarks/name/alias/tag 查询参数。
	name := strings.TrimSpace(decodeURIComponent(parsed.Fragment))
	if name == "" {
		name = firstQuery(query, "remarks", "name", "alias", "tag")
	}

	// 凭据：标准 vless 把 UUID 放在 userinfo 段；部分订阅器写成 user:uuid，
	// 凭据落在密码位（同 trojan/hysteria2 习惯），密码位非空时优先取密码位。
	uuid := strings.TrimSpace(parsed.User.Username())
	if parsed.User != nil {
		if password, ok := parsed.User.Password(); ok && strings.TrimSpace(password) != "" {
			uuid = strings.TrimSpace(password)
		}
	}

	publicKey := firstQuery(query, "pbk", "publicKey", "publickey")
	shortID := firstQuery(query, "sid", "shortId", "shortid")

	// 安全方式：显式 security 优先；带 pbk/sid 视为 Reality；否则 tls=1/true 视为普通 TLS。
	security := strings.ToLower(strings.TrimSpace(query.Get("security")))
	switch security {
	case "reality", "tls", "none":
	default:
		switch {
		case publicKey != "" || shortID != "":
			security = "reality"
		case proxyBoolValue(query.Get("tls")):
			security = "tls"
		default:
			security = "none"
		}
	}

	node := proxyNode{
		Type:        "vless",
		Name:        name,
		Server:      parsed.Hostname(),
		Port:        proxyPortOf(parsed),
		UUID:        uuid,
		Security:    security,
		Network:     strings.ToLower(networkParam(query)),
		Host:        query.Get("host"),
		Path:        query.Get("path"),
		SNI:         firstQuery(query, "sni", "peer", "serverName"),
		Flow:        strings.TrimSpace(query.Get("flow")),
		PublicKey:   publicKey,
		ShortID:     shortID,
		Fingerprint: firstQuery(query, "fp", "fingerprint"),
		Insecure:    proxyBoolValue(firstQuery(query, "insecure", "allowInsecure", "allowinsecure")),
	}
	if node.Network == "" {
		node.Network = "tcp"
	}
	if node.Path == "" && node.Network == "ws" {
		node.Path = "/"
	}
	if node.SNI == "" {
		node.SNI = node.Host
	}
	if node.SNI == "" {
		node.SNI = node.Server
	}
	// Vision（flow=xtls-rprx-vision）标记独立设置，不能放在下面的互斥 switch 里：
	// 否则 reality / tls 分支先命中后跳出，vision 这条永远判不到，节点被当成普通 VLESS，
	// 服务端强制 Vision 时会直接断开（表现为 EOF / connection reset）。
	// 部分订阅器用 xtls 参数（1/2）标记 XTLS 流控，等价于 vision。
	if strings.Contains(strings.ToLower(node.Flow), "vision") {
		node.Vision = true
	} else if xtls := strings.TrimSpace(query.Get("xtls")); xtls != "" && xtls != "0" && xtls != "none" {
		node.Vision = true
		if node.Flow == "" {
			node.Flow = "xtls-rprx-vision"
		}
	}
	switch {
	case node.UUID == "":
		return proxyNode{}, errors.New("vless 缺少 uuid")
	case node.Security == "reality":
		// REALITY：只支持 TCP / WS 传输。
		switch {
		case node.PublicKey == "":
			node.Unsupported = "REALITY 缺少公钥"
		case node.Network != "tcp" && node.Network != "ws":
			node.Unsupported = strings.ToUpper(node.Network) + " 传输暂不支持"
		}
	case node.Security != "none" && node.Security != "tls":
		node.Unsupported = "加密方式 " + node.Security + " 暂不支持"
	case node.Network != "tcp" && node.Network != "ws":
		node.Unsupported = strings.ToUpper(node.Network) + " 传输暂不支持"
	}
	node.ID = proxyNodeID(node)
	return node, nil
}

func parseTrojan(uri string) (proxyNode, error) {
	parsed, err := url.Parse(uri)
	if err != nil || parsed.Hostname() == "" {
		return proxyNode{}, errors.New("trojan 链接无效")
	}
	query := parsed.Query()
	node := proxyNode{
		Type:     "trojan",
		Name:     decodeURIComponent(parsed.Fragment),
		Server:   parsed.Hostname(),
		Port:     proxyPortOf(parsed),
		Password: parsed.User.Username(),
		Security: "tls",
		Network:  strings.ToLower(networkParam(query)),
		Host:     query.Get("host"),
		Path:     query.Get("path"),
		SNI:      query.Get("sni"),
	}
	if node.Network == "" {
		node.Network = "tcp"
	}
	if node.Path == "" && node.Network == "ws" {
		node.Path = "/"
	}
	if node.SNI == "" {
		node.SNI = node.Host
	}
	if node.SNI == "" {
		node.SNI = node.Server
	}
	if node.Password == "" {
		return proxyNode{}, errors.New("trojan 缺少密码")
	}
	if node.Network != "tcp" && node.Network != "ws" {
		node.Unsupported = strings.ToUpper(node.Network) + " 传输暂不支持"
	}
	node.ID = proxyNodeID(node)
	return node, nil
}

func parseShadowsocks(uri string) (proxyNode, error) {
	rest := uri[strings.Index(uri, "://")+3:]
	rest, fragment := splitFragment(rest)
	rest = strings.SplitN(rest, "?", 2)[0]
	if strings.Contains(rest, "/") {
		rest = strings.SplitN(rest, "/", 2)[0]
	}
	node := proxyNode{Type: "ss", Name: decodeURIComponent(fragment), Security: "none"}
	if at := strings.LastIndex(rest, "@"); at >= 0 {
		node.Server, node.Port = hostPortOrZero(rest[at+1:])
		credential := rest[:at]
		if decoded, err := decodeSubscriptionBase64(credential); err == nil &&
			strings.Contains(decoded, ":") {
			cipher, password, _ := strings.Cut(decoded, ":")
			node.Cipher, node.Password = cipher, password
		} else if cipher, password, ok := strings.Cut(credential, ":"); ok {
			node.Cipher, node.Password = cipher, password
		}
	} else if decoded, err := decodeSubscriptionBase64(rest); err == nil {
		if at := strings.LastIndex(decoded, "@"); at >= 0 {
			node.Server, node.Port = hostPortOrZero(decoded[at+1:])
			cipher, password, _ := strings.Cut(decoded[:at], ":")
			node.Cipher, node.Password = cipher, password
		}
	}
	if node.Server == "" || node.Port == 0 || node.Cipher == "" {
		return proxyNode{}, errors.New("ss 链接无效")
	}
	if strings.HasPrefix(strings.ToLower(uri), "ss://") && strings.Contains(uri, "plugin=") {
		node.Unsupported = "插件传输暂不支持"
	}
	switch strings.ToLower(node.Cipher) {
	case "aes-128-gcm", "aes-192-gcm", "aes-256-gcm", "chacha20-ietf-poly1305":
	default:
		node.Unsupported = "加密方式 " + node.Cipher + " 暂不支持"
	}
	node.ID = proxyNodeID(node)
	return node, nil
}

// parseClashLite 处理 - {name: a, type: ss, server: b, port: 1, ...} 这类单行写法。
func parseClashLite(text string) ([]proxyNode, error) {
	nodes := make([]proxyNode, 0, 32)
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "-") || !strings.Contains(line, "{") {
			continue
		}
		fields := map[string]string{}
		body := line[strings.Index(line, "{")+1:]
		body = strings.TrimSuffix(strings.TrimSpace(body), "}")
		for _, part := range strings.Split(body, ",") {
			key, value, ok := strings.Cut(part, ":")
			if !ok {
				continue
			}
			key = strings.Trim(strings.TrimSpace(key), `"'`)
			value = strings.Trim(strings.TrimSpace(value), `"'`)
			fields[strings.ToLower(key)] = value
		}
		node := proxyNode{
			Type:     strings.ToLower(fields["type"]),
			Name:     fields["name"],
			Server:   fields["server"],
			Port:     proxyIntString(fields["port"]),
			UUID:     fields["uuid"],
			Password: fields["password"],
			Cipher:   fields["cipher"],
			SNI:      fields["servername"],
			Host:     fields["ws-opts"] + fields["ws-path"],
			Path:     fields["ws-path"],
		}
		switch node.Type {
		case "vless":
			node.Security = "none"
			if strings.Contains(line, "tls: true") {
				node.Security = "tls"
			}
		case "trojan":
			node.Security = "tls"
		case "ss", "vmess", "hysteria2":
		default:
			continue
		}
		if node.Type == "vmess" || node.Type == "hysteria2" {
			node.Unsupported = map[string]string{"vmess": "VMess 暂不支持", "hysteria2": "Hysteria2 暂不支持"}[node.Type]
		}
		if node.Server == "" || node.Port == 0 {
			continue
		}
		node.ID = proxyNodeID(node)
		nodes = append(nodes, node)
	}
	if len(nodes) == 0 {
		return nil, errors.New("订阅是 Clash 配置格式，请在小火箭里导出为分享链接后再导入")
	}
	return nodes, nil
}

func splitFragment(value string) (string, string) {
	if index := strings.Index(value, "#"); index >= 0 {
		return value[:index], value[index+1:]
	}
	return value, ""
}

func decodeURIComponent(value string) string {
	decoded, err := url.PathUnescape(value)
	if err != nil {
		return value
	}
	return decoded
}

func proxyPortOf(parsed *url.URL) int {
	port, err := strconv.Atoi(parsed.Port())
	if err != nil || port <= 0 || port > 65535 {
		return 0
	}
	return port
}

func hostPortOrZero(value string) (string, int) {
	host, port, err := splitHostPortLoose(value)
	if err != nil {
		return "", 0
	}
	return host, port
}

func splitHostPortLoose(value string) (string, int, error) {
	value = strings.TrimSpace(value)
	value = strings.SplitN(value, "/", 2)[0]
	host, portText, err := net.SplitHostPort(value)
	if err != nil {
		index := strings.LastIndex(value, ":")
		if index < 0 {
			return "", 0, err
		}
		host, portText = value[:index], value[index+1:]
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port <= 0 || port > 65535 {
		return "", 0, errors.New("端口无效")
	}
	return strings.Trim(host, "[]"), port, nil
}

func proxyIntValue(value any) int {
	switch typed := value.(type) {
	case float64:
		return int(typed)
	case string:
		number, _ := strconv.Atoi(typed)
		return number
	}
	return 0
}

func proxyIntString(value string) int {
	number, _ := strconv.Atoi(strings.TrimSpace(value))
	return number
}

func proxyNodeSummary(nodes []proxyNode) string {
	counts := map[string]int{}
	unsupported := 0
	for _, node := range nodes {
		if node.Unsupported != "" {
			unsupported++
			continue
		}
		counts[node.Type]++
	}
	parts := make([]string, 0, 4)
	labels := []struct{ key, label string }{
		{"vless", "VLESS"},
		{"trojan", "Trojan"},
		{"ss", "SS"},
		{"hysteria2", "HY2"},
	}
	for _, item := range labels {
		if counts[item.key] > 0 {
			parts = append(parts, fmt.Sprintf("%s %d", item.label, counts[item.key]))
		}
	}
	summary := strings.Join(parts, " · ")
	if usable := counts["vless"] + counts["trojan"] + counts["ss"] + counts["hysteria2"]; usable > 0 {
		summary += fmt.Sprintf(" · 共 %d", usable)
	}
	if unsupported > 0 {
		if summary != "" {
			summary += " · "
		}
		summary += fmt.Sprintf("不支持 %d", unsupported)
	}
	return summary
}
