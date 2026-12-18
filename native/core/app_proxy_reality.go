package core

// App 内代理：REALITY 客户端。
//
// REALITY 不是普通 TLS：服务端只认「长得像浏览器、且 ClientHello 的
// session_id 里带正确认证块」的握手。认证块的做法（与 Xray / sing-box 一致）：
//
//  1. 用 uTLS 按浏览器指纹（chrome）生成 ClientHello，拿到它真实使用的
//     X25519 key_share 私钥；
//  2. 用该私钥和服务端公钥（pbk）做 X25519，得到共享密钥；
//  3. authKey = HKDF-SHA256(共享密钥, salt=ClientHello.Random[:20], info="REALITY")；
//  4. session_id 前 16 字节写入「版本(3) + 保留(1) + 时间戳(4) + shortId(8)」，
//     再用 AES-GCM 以 authKey 加密（nonce=Random[20:32]，附加数据=整个 ClientHello），
//     密文 32 字节正好覆盖整个 session_id；
//  5. 把改好的 ClientHello 发出去，服务端验出身份后把流量交给 VLESS 入站。
//
// 没做 Vision 流控：VLESS 请求里不声明 flow，服务端按普通 TCP 处理，兼容性最好。

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"net"
	"strings"
	"time"

	utls "github.com/bogdanfinn/utls"
)

func proxyDialReality(ctx context.Context, node proxyNode) (net.Conn, error) {
	publicKey, err := proxyDecodeKey(node.PublicKey)
	if err != nil {
		return nil, errors.New("REALITY 公钥无效")
	}
	serverPublicKey, err := ecdh.X25519().NewPublicKey(publicKey)
	if err != nil {
		return nil, errors.New("REALITY 公钥无效")
	}
	shortID, err := proxyDecodeShortID(node.ShortID)
	if err != nil {
		return nil, errors.New("REALITY shortId 无效")
	}
	base, err := proxyDialTCP(ctx, node.address())
	if err != nil {
		return nil, err
	}
	// REALITY 也吃 TLS ClientHello，握手前同样要打散。
	base = fragmentTLS(base)
	serverName := node.SNI
	if serverName == "" {
		serverName = node.Server
	}
	conn, err := proxyRealityHandshake(base, node, serverName, serverPublicKey, shortID)
	if err != nil {
		base.Close()
		return nil, err
	}
	return conn, nil
}

// proxyRealityVerify 用握手得到的 authKey 校验服务端证书：
// REALITY 服务端会返回一张临时 ed25519 证书，签名 = HMAC-SHA512(authKey, 公钥)。
// 拿到真实站点证书说明认证被拒（节点已失效、参数不对或服务端不认这个客户端）。
func proxyRealityVerify(state utls.ConnectionState, authKey []byte) error {
	if len(state.PeerCertificates) == 0 {
		return errors.New("REALITY 服务端没有提供证书")
	}
	certificate := state.PeerCertificates[0]
	publicKey, ok := certificate.PublicKey.(ed25519.PublicKey)
	if !ok {
		return errors.New("REALITY 认证被节点拒绝（返回了真实站点证书）")
	}
	hash := hmac.New(sha512.New, authKey)
	hash.Write(publicKey)
	if !hmac.Equal(hash.Sum(nil), certificate.Signature) {
		return errors.New("REALITY 认证签名不匹配（节点参数可能已失效）")
	}
	return nil
}

func proxyRealityHandshake(base net.Conn, node proxyNode, serverName string, serverPublicKey *ecdh.PublicKey, shortID []byte) (net.Conn, error) {
	uconn := utls.UClient(base, &utls.Config{
		ServerName:             serverName,
		InsecureSkipVerify:     true,
		SessionTicketsDisabled: true,
		MinVersion:             utls.VersionTLS13,
	}, proxyUTLSFingerprint(node.Fingerprint), true, false, false)
	if err := uconn.BuildHandshakeState(); err != nil {
		return nil, errors.New("REALITY 构造握手失败")
	}
	hello := uconn.HandshakeState.Hello
	// ClientHello 是 handshake 消息（4 字节头 + 2 字节版本 + 32 字节 random = 38），
	// 第 39 字节起就是 session_id，长度字节在 38。
	if hello == nil || len(hello.Raw) < 39+32 || len(hello.Random) < 32 {
		return nil, errors.New("REALITY 指纹布局异常")
	}
	hello.SessionId = make([]byte, 32)
	copy(hello.Raw[39:], hello.SessionId)
	hello.SessionId[0] = 26 // Version_x
	hello.SessionId[1] = 3  // Version_y
	hello.SessionId[2] = 27  // Version_z
	hello.SessionId[3] = 0  // reserved
	binary.BigEndian.PutUint32(hello.SessionId[4:], uint32(time.Now().Unix()))
	copy(hello.SessionId[8:], shortID)

	keyShare := uconn.HandshakeState.State13.KeyShareKeys
	var privateKey *ecdh.PrivateKey
	if keyShare != nil {
		privateKey = keyShare.Ecdhe
		if privateKey == nil {
			privateKey = keyShare.MlkemEcdhe
		}
	}
	if privateKey == nil {
		return nil, errors.New("当前指纹不支持 REALITY 需要的密钥交换")
	}
	shared, err := privateKey.ECDH(serverPublicKey)
	if err != nil {
		return nil, errors.New("REALITY 共享密钥计算失败")
	}
	authKey, err := hkdf.Key(sha256.New, shared, hello.Random[:20], "REALITY", 32)
	if err != nil {
		return nil, errors.New("REALITY 派生认证密钥失败")
	}
	block, err := aes.NewCipher(authKey)
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	// 明文取前 16 字节，密文（16 + 16 tag）原位覆盖 32 字节 session_id。
	aead.Seal(hello.SessionId[:0], hello.Random[20:32], hello.SessionId[:16], hello.Raw)
	copy(hello.Raw[39:], hello.SessionId)

	if err := uconn.HandshakeContext(context.Background()); err != nil {
		return nil, err
	}
	if err := proxyRealityVerify(uconn.ConnectionState(), authKey); err != nil {
		return nil, err
	}
	return uconn, nil
}

// proxyDecodeKey 解析 REALITY 公钥：标准 base64、URL 安全 base64、无填充 base64 都认。
func proxyDecodeKey(text string) ([]byte, error) {
	text = strings.TrimSpace(text)
	if text == "" {
		return nil, errors.New("缺少公钥")
	}
	encodings := []*base64.Encoding{
		base64.RawURLEncoding,
		base64.URLEncoding,
		base64.RawStdEncoding,
		base64.StdEncoding,
	}
	for _, encoding := range encodings {
		if decoded, err := encoding.DecodeString(text); err == nil && len(decoded) == 32 {
			return decoded, nil
		}
	}
	return nil, errors.New("公钥长度不对")
}

// proxyDecodeShortID 解析 shortId：十六进制优先，其次 base64。
func proxyDecodeShortID(text string) ([]byte, error) {
	text = strings.TrimSpace(text)
	if text == "" {
		return nil, nil
	}
	if decoded, err := hex.DecodeString(text); err == nil && len(decoded) <= 8 {
		return decoded, nil
	}
	for _, encoding := range []*base64.Encoding{base64.RawURLEncoding, base64.RawStdEncoding} {
		if decoded, err := encoding.DecodeString(text); err == nil && len(decoded) <= 8 {
			return decoded, nil
		}
	}
	return nil, errors.New("shortId 无法解析")
}

// proxyUTLSFingerprint 把订阅里的 fp 映射成 uTLS 指纹，默认 chrome。
func proxyUTLSFingerprint(text string) utls.ClientHelloID {
	switch strings.ToLower(strings.TrimSpace(text)) {
	case "firefox":
		return utls.HelloFirefox_Auto
	case "safari", "ios":
		return utls.HelloIOS_Auto
	case "edge":
		return utls.HelloEdge_Auto
	case "random", "randomized":
		return utls.HelloRandomizedALPN
	case "chrome", "":
		return utls.HelloChrome_Auto
	}
	return utls.HelloChrome_Auto
}