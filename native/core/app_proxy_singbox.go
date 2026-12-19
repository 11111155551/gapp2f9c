package core

import (
	"context"
	"errors"
	"net"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter/certificate"
	"github.com/sagernet/sing-box/adapter/endpoint"
	"github.com/sagernet/sing-box/adapter/inbound"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/adapter/service"
	"github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport/local"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/protocol/block"
	"github.com/sagernet/sing-box/protocol/shadowsocks"
	"github.com/sagernet/sing-box/protocol/trojan"
	"github.com/sagernet/sing-box/protocol/vless"
	badoption "github.com/sagernet/sing/common/json/badoption"
	M "github.com/sagernet/sing/common/metadata"
)

// singboxPlatformWriter 把 sing-box 内核日志接到 App 诊断回调，挡掉高频
// Debug/Trace，只留 Info/Warn/Error/…，与 xray 收集器口径一致。
type singboxPlatformWriter struct {
	sink func(string)
}

func (w *singboxPlatformWriter) WriteMessage(level log.Level, message string) {
	if w.sink == nil {
		return
	}
	if level > log.LevelInfo {
		return
	}
	if msg := strings.TrimSpace(message); msg != "" {
		w.sink(msg)
	}
}

// singboxContext 注入精简注册表：只注册本 App 需要的出站（block/vless/
// trojan/shadowsocks），不拉 tun/ssh/tor/wireguard 等其余协议，缩小静态链接面与
// iOS 链接风险。其余入站/endpoint/DNS/服务/证书注册表留空即可。
func singboxContext(ctx context.Context) context.Context {
	inboundReg := inbound.NewRegistry()
	outboundReg := outbound.NewRegistry()
	endpointReg := endpoint.NewRegistry()
	dnsReg := dns.NewTransportRegistry()
	serviceReg := service.NewRegistry()
	certReg := certificate.NewRegistry()

	block.RegisterOutbound(outboundReg)
	vless.RegisterOutbound(outboundReg)
	trojan.RegisterOutbound(outboundReg)
	shadowsocks.RegisterOutbound(outboundReg)

	// box 默认 DNS fallback 需要 local 系统解析器，否则初始化报 local transport not found。
	local.RegisterTransport(dnsReg)

	return box.Context(ctx, inboundReg, outboundReg, endpointReg, dnsReg, serviceReg, certReg)
}

// singboxEndpoint 是 sing-box 成熟内核的出站封装，与 xrayEndpoint 同构：
// 实例级存活 ctx + dial/close 三个接口，由代理调度层按节点缓存复用。
//
// 接入方式：每节点一个最小 box.Box（只挂一条 vless/trojan/ss 出站），
// 拨号时从 Box.Outbound() 按 tag 取出站，走 N.Dialer.DialContext。
type singboxEndpoint struct {
	box    *box.Box
	node   proxyNode
	tag    string
	once   sync.Once
	ctx    context.Context
	cancel context.CancelFunc
}

// buildSingboxTransport 按节点 Network 建 WebSocket 传输配置（path/host 对齐 xray）。
func buildSingboxTransport(node proxyNode) *option.V2RayTransportOptions {
	if node.Network != "ws" {
		return nil
	}
	transport := &option.V2RayTransportOptions{
		Type: "ws",
		WebsocketOptions: option.V2RayWebsocketOptions{
			Path: node.Path,
		},
	}
	if node.Host != "" {
		transport.WebsocketOptions.Headers = badoption.HTTPHeader{
			"Host": badoption.Listable[string]{node.Host},
		}
	}
	return transport
}

// buildSingboxOutbound 把节点参数映射成 sing-box 出站配置。
func buildSingboxOutbound(node proxyNode) (option.Outbound, error) {
	serverPort := uint16(node.Port)
	tls := buildSingboxTLS(node)
	transport := buildSingboxTransport(node)

	switch node.Type {
	case "vless":
		out := &option.VLESSOutboundOptions{
			ServerOptions: option.ServerOptions{Server: node.Server, ServerPort: serverPort},
			UUID:          node.UUID,
			Flow:          node.Flow,
			OutboundTLSOptionsContainer: option.OutboundTLSOptionsContainer{TLS: tls},
			Transport:      transport,
		}
		return option.Outbound{Type: "vless", Tag: "proxy", Options: out}, nil
	case "trojan":
		out := &option.TrojanOutboundOptions{
			ServerOptions: option.ServerOptions{Server: node.Server, ServerPort: serverPort},
			Password:      node.Password,
			OutboundTLSOptionsContainer: option.OutboundTLSOptionsContainer{TLS: tls},
			Transport:      transport,
		}
		return option.Outbound{Type: "trojan", Tag: "proxy", Options: out}, nil
	case "ss", "shadowsocks":
		out := &option.ShadowsocksOutboundOptions{
			ServerOptions: option.ServerOptions{Server: node.Server, ServerPort: serverPort},
			Method:        node.Cipher,
			Password:      node.Password,
		}
		return option.Outbound{Type: "shadowsocks", Tag: "proxy", Options: out}, nil
	default:
		return option.Outbound{}, errors.New("sing-box 内核暂不支持节点类型：" + node.Type)
	}
}

// buildSingboxTLS 按节点 Security 建 Reality / TLS 配置。
func buildSingboxTLS(node proxyNode) *option.OutboundTLSOptions {
	if node.Security != "reality" && node.Security != "tls" {
		return nil
	}
	fp := node.Fingerprint
	if fp == "" {
		fp = "chrome"
	}
	tlsOpt := &option.OutboundTLSOptions{
		Enabled:    true,
		ServerName: node.SNI,
		// 这类 WS/TLS 节点的边缘 ALB 证书是私有 CA 签发（链不全、公网信任
		// 链校验不到根），sing-box 默认走严格 CA 校验，握手阶段会一直挂住直到
		// 超时；xray/Shadowrocket 对同类链宽松放行。这里 tls 出站统一放宽校验，
		// 对齐 xray 与小火箭行为。reality 走独立握手校验，不受该字段影响。
		Insecure: node.Security == "tls" || node.Insecure,
		UTLS: &option.OutboundUTLSOptions{
			Enabled:     true,
			Fingerprint: fp,
		},
	}
	if node.Security == "reality" {
		tlsOpt.Reality = &option.OutboundRealityOptions{
			Enabled:   true,
			PublicKey: node.PublicKey,
			ShortID:   node.ShortID,
		}
	}
	return tlsOpt
}

func newSingboxEndpoint(node proxyNode, cacheDir string, sink func(string)) (*singboxEndpoint, error) {
	out, err := buildSingboxOutbound(node)
	if err != nil {
		return nil, err
	}
	ctx := singboxContext(context.Background())
	options := option.Options{Outbounds: []option.Outbound{out}}
	// box 因挂载 PlatformLogWriter 会强制初始化 cache-file；默认路径是相对当前
	// 目录的 cache.db，iOS 沙盒的 bundle 目录只读，打开报 operation not
	// permitted。这里把缓存文件落到 App 可写数据目录（与 proxy-agent.json
	// 同目录），按节点一个独立 db，避免 bbolt 排他锁互相阻塞。
	if cacheDir != "" {
		options.Experimental = &option.ExperimentalOptions{
			CacheFile: &option.CacheFileOptions{
				Enabled: true,
				Path:    filepath.Join(cacheDir, "singbox-"+node.ID+".db"),
			},
		}
	}
	b, err := box.New(box.Options{
		Context:          ctx,
		PlatformLogWriter: &singboxPlatformWriter{sink: sink},
		Options:          options,
	})
	if err != nil {
		return nil, err
	}
	if sink != nil {
		sink("sing-box: box.New 完成")
	}
	if err := b.Start(); err != nil {
		_ = b.Close()
		return nil, err
	}
	if sink != nil {
		sink("sing-box: b.Start 完成")
	}
	sbCtx, cancel := context.WithCancel(context.Background())
	return &singboxEndpoint{
		box:    b,
		node:   node,
		tag:    out.Tag,
		ctx:    sbCtx,
		cancel: cancel,
	}, nil
}

// dial 通过 sing-box 出站拨到 target（host:port），返回一条已打通到目标的连接。
func (e *singboxEndpoint) dial(_ context.Context, target string) (net.Conn, error) {
	ob, ok := e.box.Outbound().Outbound(e.tag)
	if !ok {
		return nil, errors.New("sing-box 出站未就绪")
	}
	host, portStr, err := net.SplitHostPort(target)
	if err != nil {
		return nil, err
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		return nil, err
	}
	dest := M.ParseSocksaddrHostPort(host, uint16(port))
	return ob.DialContext(e.ctx, "tcp", dest)
}

func (e *singboxEndpoint) close() {
	e.once.Do(func() {
		e.cancel()
		_ = e.box.Close()
	})
}
