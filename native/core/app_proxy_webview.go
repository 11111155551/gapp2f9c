package core

import (
	"bufio"
	"io"
	"net"
	"net/http"
	"strings"
	"time"
)

// 内嵌浏览器（WKWebView）走不了 SOCKS5：iOS 17 的
// WKWebsiteDataStore.proxyConfigurations 只认 HTTP CONNECT 代理。
// 所以这里在本地再开一个端口，专门把 CONNECT 转发进同一条拨号链路，
// 节点选择、Vision 帧、流量统计都复用 agent.dial。
type webviewConnectServer struct {
	agent    *proxyAgent
	listener net.Listener
}

func (server *webviewConnectServer) serve() {
	for {
		conn, err := server.listener.Accept()
		if err != nil {
			return
		}
		go server.handle(conn)
	}
}

func (server *webviewConnectServer) handle(client net.Conn) {
	defer client.Close()
	reader := bufio.NewReader(client)
	_ = client.SetReadDeadline(time.Now().Add(20 * time.Second))
	request, err := http.ReadRequest(reader)
	if err != nil {
		return
	}
	_ = client.SetReadDeadline(time.Time{})
	if request.Method != http.MethodConnect {
		server.forward(client, reader, request)
		return
	}
	target := request.Host
	if !strings.Contains(target, ":") {
		target += ":443"
	}
	upstream, err := server.agent.dial(target)
	if err != nil {
		_, _ = io.WriteString(client, "HTTP/1.1 502 Bad Gateway\r\n\r\n")
		return
	}
	defer upstream.Close()
	if _, err := io.WriteString(client, "HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil {
		return
	}
	go func() {
		_, _ = io.Copy(upstream, reader)
		_ = upstream.Close()
	}()
	_, _ = io.Copy(client, upstream)
}

// forward 处理明文 HTTP（WebView 打开 http:// 站点时不会发 CONNECT）。
func (server *webviewConnectServer) forward(client net.Conn, reader *bufio.Reader, request *http.Request) {
	host := request.URL.Host
	if host == "" {
		host = request.Host
	}
	if !strings.Contains(host, ":") {
		host += ":80"
	}
	upstream, err := server.agent.dial(host)
	if err != nil {
		_, _ = io.WriteString(client, "HTTP/1.1 502 Bad Gateway\r\n\r\n")
		return
	}
	defer upstream.Close()
	if err := request.Write(upstream); err != nil {
		return
	}
	go func() {
		_, _ = io.Copy(upstream, reader)
		_ = upstream.Close()
	}()
	_, _ = io.Copy(client, upstream)
}

// startWebViewProxyLocked 在 SOCKS 端口旁边再挂一个 CONNECT 端口。
// 端口只是给内嵌浏览器用，绑不上就算了，不影响主代理。
func (agent *proxyAgent) startWebViewProxyLocked(socksPort int) {
	agent.stopWebViewProxyLocked()
	base := socksPort + 1
	for attempt := 0; attempt < 8; attempt++ {
		candidate := base + attempt
		if candidate <= 0 || candidate > 65530 {
			candidate = 0
		}
		listener, err := net.Listen("tcp", "127.0.0.1:"+itoa(candidate))
		if err != nil {
			continue
		}
		agent.webListener = listener
		if address, ok := listener.Addr().(*net.TCPAddr); ok {
			agent.webPort = address.Port
		}
		go (&webviewConnectServer{agent: agent, listener: listener}).serve()
		return
	}
	agent.webPort = 0
}

func (agent *proxyAgent) stopWebViewProxyLocked() {
	if agent.webListener != nil {
		_ = agent.webListener.Close()
		agent.webListener = nil
	}
	agent.webPort = 0
}

func itoa(value int) string {
	if value == 0 {
		return "0"
	}
	digits := [8]byte{}
	index := len(digits)
	for value > 0 && index > 0 {
		index--
		digits[index] = byte('0' + value%10)
		value /= 10
	}
	return string(digits[index:])
}