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
	"net"
	"strconv"
	"sync"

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
}

// xrayCollector 把 xray 内核日志消息接到 App 诊断回调。
type xrayCollector struct {
	sink func(string)
}

func (c *xrayCollector) Handle(msg clog.Message) {
	if c.sink == nil || msg == nil {
		return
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
	ep := &xrayEndpoint{instance: inst, node: node, sink: sink}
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
func (e *xrayEndpoint) dial(ctx context.Context, target string) (net.Conn, error) {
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
	return xcore.Dial(ctx, e.instance, dest)
}

func (e *xrayEndpoint) close() {
	if e == nil || e.instance == nil {
		return
	}
	e.once.Do(func() {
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
		stream["tlsSettings"] = map[string]any{
			"serverName":   node.SNI,
			"fingerprint":  orDefault(node.Fingerprint, "chrome"),
			"allowInsecure": node.Insecure,
		}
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
			wsSettings["headers"] = map[string]any{"Host": node.Host}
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
		"log": map[string]any{"loglevel": "warning"},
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
