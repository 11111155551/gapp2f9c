package core

// App 内代理：VLESS + XTLS Vision（flow=xtls-rprx-vision）客户端。
//
// 机场节点普遍开 Vision：服务端看到 flow 为 vision 才会收流量，
// 客户端不发或发错了就会被直接断开，表现是「上行有、下行 0、EOF」。
//
// 帧格式（与 Xray 的 proxy.XtlsPadding / XtlsUnpadding 一致）：
//
//	首帧：[uuid 16][cmd 1][contentLen 2][paddingLen 2][content][padding]
//	后续：[cmd 1][contentLen 2][paddingLen 2][content][padding]
//
// cmd = 0x00 继续（后面还有帧）；0x01 本帧结束（之后是裸数据）；
// 0x02 结束并允许直拷。服务端那一侧只用前两个，读到 0x01/0x02 就停帧。
//
// 本实现不做 XTLS 的 splice 直拷（那是省 CPU 的优化，不影响互通），
// 只负责把帧封对、解对；首帧按 Xray 的做法长 padding 到 900 字节以上，
// 把 VLESS 头的长度特征打散。

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"io"
	"math/big"
	"net"
	"sync"
	"time"
)

const (
	visionCommandContinue byte = 0x00
	visionCommandEnd      byte = 0x01
)

// visionConn 把一条已经建好的 VLESS 连接（TLS/WS 之上）包成 Vision 流。
type visionConn struct {
	net.Conn
	uuid []byte

	writeMu sync.Mutex
	firstWrite bool

	readMu   sync.Mutex
	readMode int // 0=等首帧头 1=等帧头 2=裸数据
	pending  []byte
}

func newVisionConn(conn net.Conn, uuid []byte) *visionConn {
	return &visionConn{Conn: conn, uuid: uuid, firstWrite: true}
}

func (conn *visionConn) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	conn.writeMu.Lock()
	defer conn.writeMu.Unlock()
	frame := conn.frame(p)
	if _, err := conn.Conn.Write(frame); err != nil {
		return 0, err
	}
	return len(p), nil
}

// frame 组一帧：首帧带 uuid，并按 Xray 的做法补长 padding。
func (conn *visionConn) frame(content []byte) []byte {
	contentLen := len(content)
	var paddingLen int
	if conn.firstWrite {
		if random, err := rand.Int(rand.Reader, big.NewInt(500)); err == nil {
			paddingLen = int(random.Int64()) + 900 - contentLen
		}
		if paddingLen < 0 {
			paddingLen = 0
		}
		if paddingLen > 2000 {
			paddingLen = 2000
		}
	} else {
		if random, err := rand.Int(rand.Reader, big.NewInt(256)); err == nil {
			paddingLen = int(random.Int64())
		}
	}
	command := visionCommandContinue
	size := 5 + contentLen + paddingLen
	if conn.firstWrite {
		size += len(conn.uuid)
	}
	buffer := make([]byte, 0, size)
	if conn.firstWrite {
		buffer = append(buffer, conn.uuid...)
	}
	buffer = append(buffer,
		command,
		byte(contentLen>>8), byte(contentLen),
		byte(paddingLen>>8), byte(paddingLen),
	)
	buffer = append(buffer, content...)
	buffer = append(buffer, make([]byte, paddingLen)...)
	conn.firstWrite = false
	return buffer
}

func (conn *visionConn) Read(p []byte) (int, error) {
	conn.readMu.Lock()
	defer conn.readMu.Unlock()
	for len(conn.pending) == 0 {
		if err := conn.next(); err != nil {
			return 0, err
		}
	}
	n := copy(p, conn.pending)
	conn.pending = conn.pending[n:]
	return n, nil
}

// next 读出一段可交付的数据放进 pending。
func (conn *visionConn) next() error {
	switch conn.readMode {
	case 2: // 已经切到裸数据
		buffer := make([]byte, 32*1024)
		n, err := conn.Conn.Read(buffer)
		if n > 0 {
			conn.pending = buffer[:n]
			return nil
		}
		return err
	case 0: // 首帧：先看是不是带 uuid 的 vision 帧
		head := make([]byte, len(conn.uuid)+5)
		if _, err := io.ReadFull(conn.Conn, head); err != nil {
			return err
		}
		if !equalBytes(head[:len(conn.uuid)], conn.uuid) {
			// 对端没按 Vision 发（老服务端或参数不匹配），把读到的原样交出去，
			// 后面一直裸转发，不至于整条连接报废。
			conn.readMode = 2
			conn.pending = head
			return nil
		}
		conn.readMode = 1
		return conn.readFrame(body(head[len(conn.uuid):], 0))
	case 1: // 普通帧头
		head := make([]byte, 5)
		if _, err := io.ReadFull(conn.Conn, head); err != nil {
			return err
		}
		return conn.readFrame(head)
	}
	return nil
}

// readFrame 解析 [cmd][contentLen 2][paddingLen 2]，把内容读进 pending。
func (conn *visionConn) readFrame(head []byte) error {
	if len(head) < 5 {
		return errors.New("Vision 帧头不完整")
	}
	command := head[0]
	contentLen := int(binary.BigEndian.Uint16(head[1:3]))
	paddingLen := int(binary.BigEndian.Uint16(head[3:5]))
	if contentLen > 0 {
		content := make([]byte, contentLen)
		if _, err := io.ReadFull(conn.Conn, content); err != nil {
			return err
		}
		conn.pending = append(conn.pending, content...)
	}
	if paddingLen > 0 {
		if _, err := io.CopyN(io.Discard, conn.Conn, int64(paddingLen)); err != nil {
			return err
		}
	}
	// 0x00 表示后面还有帧；0x01/0x02 之后就是裸数据。
	if command == visionCommandContinue {
		conn.readMode = 1
	} else {
		conn.readMode = 2
	}
	return nil
}

// body 取 offset 起的剩余字节。
func body(data []byte, offset int) []byte {
	if offset >= len(data) {
		return nil
	}
	return data[offset:]
}

// visionAddons VLESS 请求里的 addons（protobuf）：field 1 = flow 字符串。
func visionAddons(flow string) []byte {
	if flow == "" {
		return nil
	}
	payload := append([]byte{0x0a, byte(len(flow))}, flow...)
	return payload
}

// visionAlive 只是给测试/调试看的占位，确保编译期引用 time。
var _ = time.Second