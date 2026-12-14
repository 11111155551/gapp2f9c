package core

import (
	"math/rand"
	"net"
	"sync"
	"time"
)

// tlsFragmentConn 把第一块 TLS ClientHello 拆成几段分别发出。
//
// TLS 握手的 ClientHello 里 SNI 是明文，一次性整块发出去时，按特征串匹配
// 的设备可以在握手阶段直接回 RST —— 表现就是「连接被重置」，而同一批节点
// 在会做 TLS 分片的客户端（小火箭之类）里却一切正常。这里只处理第一块写，
// 之后全部直通，开销只有几毫秒。
type tlsFragmentConn struct {
	net.Conn
	once sync.Once
}

func fragmentTLS(conn net.Conn) net.Conn {
	if conn == nil {
		return nil
	}
	return &tlsFragmentConn{Conn: conn}
}

func (c *tlsFragmentConn) Write(b []byte) (int, error) {
	fragmented := false
	c.once.Do(func() {
		if len(b) >= 128 && b[0] == 0x16 && b[1] == 0x03 {
			fragmented = true
		}
	})
	if !fragmented {
		return c.Conn.Write(b)
	}
	segments := 3 + rand.Intn(3) // 3-5 段，够打散 SNI 又不至于太碎
	written := 0
	rest := b
	for i := 0; i < segments && len(rest) > 0; i++ {
		size := len(rest) / (segments - i)
		if i == segments-1 {
			size = len(rest)
		} else {
			size += rand.Intn(16) - 8
		}
		if size < 1 {
			size = 1
		}
		if size > len(rest) {
			size = len(rest)
		}
		n, err := c.Conn.Write(rest[:size])
		written += n
		if err != nil {
			return written, err
		}
		rest = rest[size:]
		if i < segments-1 {
			time.Sleep(time.Duration(2+rand.Intn(3)) * time.Millisecond)
		}
	}
	if len(rest) > 0 {
		n, err := c.Conn.Write(rest)
		return written + n, err
	}
	return written, nil
}