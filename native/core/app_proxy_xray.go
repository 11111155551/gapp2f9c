package core

// xray 内核出站封装：用成熟开源内核（xray-core）替换手写的 VLESS / Trojan / SS
// 出站。节点参数在这里转成 xray JSON 配置，起一个内核实例；拨号通过官方库化
// 接口 xcore.Dial 直接 dispatch 到目标站，不再起本地 socks 端口、不走 loopback。
//
// 只接入 xray 原生支持的协议：vless / trojan / shadowsocks。Hysteria2 仍走自研
// 内核（xray 没有 HY2 出站），在 agent 拨号处回退。

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"strconv"
	"sync"
	"time"

	xcore "github.com/xtls/xray-core/core"
	// 注册全部组件：JSON 配置加载器、proxyman 收发件、各协议出站与传输层。
	// 缺任何一个，StartInstance 都会报「xxx is not registered」。
	_ "github.com/xtls/xray-core/main/distro/all"
	xnet "github.com/xtls/xray-core/common/net"
	clog "github.com/xtls/xray-core/common/log"
	applog "github.com/xtls/xray-core/app/log"
)

// xrayEndpoint 一个选中节点对应的内核实例。同一节点复用实例，不每条连接重建。
type xrayEndpoint struct {
	instance *xcore.Instance
	node     proxyNode
	sink     func(string)
	once     sync.Once
	// ctx 是实例级存活上下文：xcore.Dial 是半异步（Dispatch 起 goroutine 后
	// 立即返回，真正的出站握手在后台 goroutine 里进行），不能在 Dial 返回后
	// 就取消拨号 ctx，否则异步出站握手会被掐断，TCP 拨号报 operation was
	// canceled。ctx 只在实例 close() 时取消。
	ctx    context.Context
	cancel context.CancelFunc
}

// xrayCollector 把 xray 内核日志消息接到 App 诊断回调。
type xrayCollector struct {
	sink func(string)
}

func (c *xrayCollector) Handle(msg clog.Message) {
	if c.sink == nil || msg == nil {
		return
	}
	// RegisterHandler 是全局注册、绕过了内核的级别过滤，这里按 Severity 再挡一道：
	// 高频的 XTLS Vision 封帧 Debug（XtlsPadding / Unpadding / FilterTls）不进 App
	// 日志回调，避免每条封帧都过 agent 锁、序列化并刷 UI 列表拖慢真机。
	if gm, ok := msg.(*clog.GeneralMessage); ok {
		// 只挡高频的 Vision 封帧 Debug；Info/Warning/Error 保留——握手失败、
		// connection reset 这类诊断在内核里常记为 Info，不能一并滤掉。
		if gm.Severity == clog.Severity_Debug {
			return
		}
	}
	c.sink(msg.String())
}

// xrayMultiHandler 保留 xray 自身 logger 的同时，追加我们的收集器。
type xrayMultiHandler struct {
	primary clog.Handler
	mine    clog.Handler
}

func (h *xrayMultiHandler) Handle(msg clog.Message) {
	if h.primary != nil {
		h.primary.Handle(msg)
	}
	if h.mine != nil {
		h.mine.Handle(msg)
	}
}

func newXrayEndpoint(node proxyNode, sink func(string)) (*xrayEndpoint, error) {
	cfg, err := buildXrayConfig(node)
	if err != nil {
		return nil, err
	}
	inst, err := xcore.StartInstance("json", cfg)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(context.Background())
	ep := &xrayEndpoint{instance: inst, node: node, sink: sink, ctx: ctx, cancel: cancel}
	ep.attachLogger()
	return ep, nil
}

// attachLogger 取实例自带的 logger，包成多播后重新注册，让内核的 Reality/VLESS
// 握手错误能进到 App 诊断日志，而不是只在首包 Read 冒一个笼统的 EOF。
func (e *xrayEndpoint) attachLogger() {
	collector := &xrayCollector{sink: e.sink}
	var primary clog.Handler
	if f := e.instance.GetFeature((*applog.Instance)(nil)); f != nil {
		if h, ok := f.(clog.Handler); ok {
			primary = h
		}
	}
	clog.RegisterHandler(&xrayMultiHandler{primary: primary, mine: collector})
}

// dial 通过内核实例拨到 target（host:port），返回一条已打通到目标的连接。
// 用实例级 e.ctx：xcore.Dial 半异步，出站握手在后台 goroutine 进行，不能在
// Dial 返回后取消，也不跟随上游请求 ctx（上游连接抖动不应掐断内核握手）。
func (e *xrayEndpoint) dial(_ context.Context, target string) (net.Conn, error) {
	host, portText, err := net.SplitHostPort(target)
	if err != nil {
		return nil, err
	}
	portNum, err := strconv.Atoi(portText)
	if err != nil || portNum <= 0 || portNum > 65535 {
		return nil, errors.New("目标端口无效")
	}
	port, err := xnet.PortFromInt(uint32(portNum))
	if err != nil {
		return nil, err
	}
	dest := xnet.TCPDestination(xnet.ParseAddress(host), port)
	conn, err := xcore.Dial(e.ctx, e.instance, dest)
	if err != nil {
		return nil, err
	}
	return &xrayWatchConn{Conn: conn, sink: e.sink, target: target}, nil
}

// xrayWatchConn 记录首包读取情况：xcore.Dial 半异步，握手在后台，拨号返回
// 不代表隧道已通；真机上常是首包 Read 0 字节 / EOF，这里把首包字节与错误落
// 诊断日志，区分「拨号层失败」和「握手后转发层失败」。
type xrayWatchConn struct {
	net.Conn
	sink      func(string)
	target    string
	firstOnce sync.Once
}

func (c *xrayWatchConn) Read(buffer []byte) (int, error) {
	n, err := c.Conn.Read(buffer)
	c.firstOnce.Do(func() {
		if c.sink != nil {
			c.sink(fmt.Sprintf("xray 首包 Read %d 字节（目标 %s），err=%v", n, c.target, err))
		}
	})
	return n, err
}

// resolveNodeServerForXray 把节点服务器域名先解析成 IP 填进节点副本。
// 真机上 xray 内部对节点域名做内联解析不稳（纯 Go resolver 在 iOS 受限环境下
// 解析会被取消/失败），这里复用自研已验证的解析路径（系统 DNS + DoH 兜底 +
// 5 分钟缓存），配置里直接填 IP。SNI / Reality serverName 仍是域名，握手不受影响。
// 解析不出则原样返回，退回 xray 内部拨号。
func resolveNodeServerForXray(node proxyNode) proxyNode {
	node.Server = normalizeIDNHost(node.Server)
	if net.ParseIP(node.Server) != nil {
		return node
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	ips := proxyResolveNodeHosts(ctx, node.Server)
	if len(ips) == 0 {
		return node
	}
	node.Server = ips[0]
	return node
}

func (e *xrayEndpoint) close() {
	if e == nil || e.instance == nil {
		return
	}
	e.once.Do(func() {
		if e.cancel != nil {
			e.cancel()
		}
		_ = e.instance.Close()
	})
}

// buildXrayConfig 把节点参数落成 xray 出站配置 JSON。
func buildXrayConfig(node proxyNode) ([]byte, error) {
	network := node.Network
	if network == "" {
		network = "tcp"
	}
	stream := map[string]any{
		"network": network,
		// 显式 TCP keepalive：到节点的长连接靠保活探测防止中间 NAT/运营商
		// 把空闲连接静默回收，也避免被服务端按空闲踢掉后回一个 RST。
		"sockopt": map[string]any{
			"tcpKeepAliveIdle":      15,
			"tcpKeepAliveInterval": 15,
		},
	}
	switch node.Security {
	case "reality":
		stream["security"] = "reality"
		stream["realitySettings"] = map[string]any{
			"serverName":  node.SNI,
			"publicKey":   node.PublicKey,
			"shortId":     node.ShortID,
			"fingerprint": orDefault(node.Fingerprint, "chrome"),
		}
	case "tls":
		stream["security"] = "tls"
		tlsSettings := map[string]any{
			"serverName":  node.SNI,
			"fingerprint": orDefault(node.Fingerprint, "chrome"),
		}
		// 注意：该 xray 版本在 2026-06-01 后已移除 allowInsecure 字段
		// （写 true 会在配置 Build 阶段直接报 removed feature，整个出站构造失败）；
		// 跳过校验无开关可用，证书校验走内核默认，不再写 allowInsecure。
		// WS 子协议跑在 HTTP/1.1 之上：显式把 ALPN 钉到 http/1.1，避免真机
		// 中间盒在 TLS 握手里协商出 h2 后按 HTTP/2 拆解 WebSocket 升级帧，
		// 表现为握手后立刻 close 1005 / 收不到首包。
		if network == "ws" {
			tlsSettings["alpn"] = []string{"http/1.1"}
		}
		stream["tlsSettings"] = tlsSettings
	default:
		stream["security"] = "none"
	}

	// WebSocket 传输的路径与 Host。
	if network == "ws" {
		wsSettings := map[string]any{}
		if node.Path != "" {
			wsSettings["path"] = node.Path
		}
		if node.Host != "" {
			// Host 走 wsSettings 顶层 host 字段；不再往 headers 里写 Host
			//（xray 已弃用该写法，双写只会触发弃用警告，顶层 host 优先生效）。
			wsSettings["host"] = node.Host
		}
		stream["wsSettings"] = wsSettings
	}

	var protocol string
	settings := map[string]any{}
	switch node.Type {
	case "vless":
		protocol = "vless"
		user := map[string]any{
			"id":         node.UUID,
			"encryption": "none",
		}
		if node.Flow != "" {
			user["flow"] = node.Flow
		}
		settings["vnext"] = []map[string]any{{
			"address": node.Server,
			"port":    node.Port,
			"users":   []map[string]any{user},
		}}
	case "trojan":
		protocol = "trojan"
		server := map[string]any{
			"address":  node.Server,
			"port":     node.Port,
			"password": node.Password,
		}
		if node.Flow != "" {
			server["flow"] = node.Flow
		}
		settings["servers"] = []map[string]any{server}
	case "ss", "shadowsocks":
		protocol = "shadowsocks"
		settings["servers"] = []map[string]any{{
			"address":  node.Server,
			"port":     node.Port,
			"method":   node.Cipher,
			"password": node.Password,
		}}
	default:
		return nil, errors.New("xray 内核暂不支持节点类型：" + node.Type)
	}

	cfg := map[string]any{
		// 诊断阶段用 info：Reality/VLESS 握手失败在内核里常记为 Info，
		// warning 级别会把这些真实原因滤掉，真机上只剩首包 EOF。
		"log": map[string]any{"loglevel": "info"},
		"outbounds": []map[string]any{{
			"protocol":      protocol,
			"settings":      settings,
			"streamSettings": stream,
		}},
	}
	return json.Marshal(cfg)
}

func orDefault(value, fallback string) string {
	if value == "" {
		return fallback
	}
	return value
}
