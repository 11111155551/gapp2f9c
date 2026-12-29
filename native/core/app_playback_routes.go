package core

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"sort"
	"strings"
	"time"
)

type nativePlaybackChoice struct {
	source          string
	danmakuID       string
	danmakuFile     string
	danmakuCached   *nativeOfflineDanmaku
	danmakuModTime  int64
	danmakuFileSize int64
	danmakuSource   string
	danmakuSeries   string
	danmakuVideo    string
	media           []ProviderMedia
	index           int
	qualities       []int
	streamSession   string
	created         time.Time
}

func nativePlaybackChoices(media ProviderMedia, quality int) nativePlaybackChoice {
	choice := nativePlaybackChoice{qualities: []int{}}
	seen := map[string]bool{}
	qualities := map[int]bool{}
	for _, option := range append([]ProviderMedia{media}, media.Variants...) {
		if !IsProviderHTTPMediaURL(option.URL) {
			continue
		}
		identity := option.URL + "\x00" + option.Referer + "\x00" + hex.EncodeToString(option.CENCKey) + "\x00" + hex.EncodeToString(option.HLSKey)
		if seen[identity] {
			continue
		}
		seen[identity] = true
		option.Variants = nil
		choice.media = append(choice.media, option)
		if option.Quality > 0 {
			qualities[option.Quality] = true
		}
	}
	sort.SliceStable(choice.media, func(i, j int) bool { return choice.media[i].Quality > choice.media[j].Quality })
	for value := range qualities {
		choice.qualities = append(choice.qualities, value)
	}
	sort.Sort(sort.Reverse(sort.IntSlice(choice.qualities)))
	if quality > 0 && qualities[quality] {
		filtered := make([]ProviderMedia, 0, len(choice.media))
		for _, option := range choice.media {
			if option.Quality == quality {
				filtered = append(filtered, option)
			}
		}
		choice.media = filtered
	}
	return choice
}

func (engine *nativeEngine) streamServer() (*nativeStreamServer, error) {
	engine.mu.Lock()
	defer engine.mu.Unlock()
	if engine.stream == nil {
		stream, err := newNativeStreamServer(engine.downloader)
		if err != nil {
			return nil, err
		}
		engine.stream = stream
	}
	return engine.stream, nil
}

func (engine *nativeEngine) nativeOpenPlayback(ctx context.Context, choice nativePlaybackChoice) (nativePlan, error) {
	if err := ctx.Err(); err != nil {
		return nativePlan{}, err
	}
	if choice.index < 0 || choice.index >= len(choice.media) {
		return nativePlan{}, errors.New("该集没有其他可用的播放线路")
	}
	media := choice.media[choice.index]
	if !IsProviderHTTPMediaURL(media.URL) {
		return nativePlan{}, errors.New("站源未返回有效的播放地址")
	}
	tokenBytes := make([]byte, 24)
	if _, err := rand.Read(tokenBytes); err != nil {
		return nativePlan{}, errors.New("无法初始化播放会话")
	}
	planHeaders := map[string]string{"User-Agent": UserAgent, "Referer": media.Referer}
	if media.Credentials != nil {
		// 播放头全量进计划（Authorization/自定义 token 等），
		// 站源给的 UA/Referer 覆盖默认值；流代理侧另经 credentials 注入。
		for name, value := range media.Credentials.Headers {
			planHeaders[name] = value
		}
		if media.Credentials.UserAgent != "" {
			planHeaders["User-Agent"] = media.Credentials.UserAgent
		}
		if media.Credentials.Referer != "" {
			planHeaders["Referer"] = media.Credentials.Referer
		}
	}
	plan := nativePlan{
		DanmakuID: choice.danmakuVideo,
		URL:       media.URL, RawURL: media.URL, Headers: planHeaders,
		Key: hex.EncodeToString(media.CENCKey), Quality: media.Quality, Qualities: choice.qualities,
		RouteIndex: choice.index, RouteCount: len(choice.media), Session: hex.EncodeToString(tokenBytes),
		Live:       isLiveMediaURL(media.URL),
	}
	if media.Credentials != nil && !media.Credentials.Expires.IsZero() {
		if !time.Now().Before(media.Credentials.Expires) {
			return nativePlan{}, errors.New("播放凭证已过期，请重新解析播放")
		}
		plan.ExpiresAt = media.Credentials.Expires.UnixMilli()
	}
	stream, err := engine.streamServer()
	if err != nil {
		return nativePlan{}, err
	}
	if err := stream.ensureLoopback(ctx); err != nil {
		return nativePlan{}, err
	}
	plan.URL, choice.streamSession = stream.nativeOpen(choice.source, media)
	if len(media.CENCKey) > 0 {
		plan.DecryptedURL = plan.URL + "?decrypt=1"
	}
	// 派生局域网起源喂流地址给 AvPlayer（AirPlay 投影自拉流）；本机 mpv 仍走回环 plan.URL。
	if lanBase := stream.lanSelfBase(); lanBase != "" && plan.URL != "" {
		path := strings.TrimPrefix(plan.URL, stream.address)
		if lanURL := lanBase + path; lanURL != lanBase {
			if len(media.CENCKey) > 0 {
				lanURL += "?decrypt=1"
			}
			plan.LanURL = lanURL
		}
	}
	choice.created = time.Now()
	engine.registerPlayback(plan.Session, choice, stream)
	if err := ctx.Err(); err != nil {
		engine.nativeReleasePlayback(plan.Session)
		return nativePlan{}, err
	}
	if len(media.CENCKey) > 0 && ctx.Value(nativePreloadKey{}) == nil {
		go stream.warmCENC(choice.streamSession)
	}
	return plan, nil
}

func (engine *nativeEngine) registerPlayback(session string, choice nativePlaybackChoice, stream *nativeStreamServer) {
	engine.mu.Lock()
	if engine.playbacks == nil {
		engine.playbacks = map[string]nativePlaybackChoice{}
	}
	var expired []string
	for token, old := range engine.playbacks {
		if time.Since(old.created) > 12*time.Hour {
			expired = append(expired, old.streamSession)
			delete(engine.playbacks, token)
		}
	}
	if len(engine.playbacks) >= 8 {
		oldest := ""
		for token, old := range engine.playbacks {
			if oldest == "" || old.created.Before(engine.playbacks[oldest].created) {
				oldest = token
			}
		}
		expired = append(expired, engine.playbacks[oldest].streamSession)
		delete(engine.playbacks, oldest)
	}
	engine.playbacks[session] = choice
	activeStream := stream
	if activeStream == nil {
		activeStream = engine.stream
	}
	engine.mu.Unlock()
	if activeStream != nil {
		for _, token := range expired {
			if token != "" {
				activeStream.nativeRelease(token)
			}
		}
	}
}

func (engine *nativeEngine) attachLocalDecryptedStream(ctx context.Context, plan nativePlan) nativePlan {
	if !plan.Local || plan.Key == "" || plan.URL == "" {
		return plan
	}
	key, err := hex.DecodeString(plan.Key)
	if err != nil || len(key) == 0 {
		return plan
	}
	stream, err := engine.streamServer()
	if err != nil {
		return plan
	}
	if err := stream.ensureLoopback(ctx); err != nil {
		return plan
	}
	decryptedURL, streamSession := stream.nativeOpenLocalCENC(plan.URL, key)
	plan.DecryptedURL = decryptedURL
	plan.Session = streamSession
	engine.registerPlayback(plan.Session, nativePlaybackChoice{
		streamSession: streamSession,
		created:       time.Now(),
	}, stream)
	return plan
}

func (engine *nativeEngine) attachLocalPlayback(ctx context.Context, plan nativePlan, dramaID string, index int) nativePlan {
	plan = engine.attachLocalDecryptedStream(ctx, plan)
	if !plan.Local || engine.downloads == nil {
		return plan
	}
	record, file, ok := engine.downloads.recordSnapshot(dramaID, index)
	if !ok {
		return plan
	}
	cached, modTime, fileSize, hasOffline := readOfflineDanmakuWithMeta(file)
	var danmakuSource, danmakuSeries, danmakuVideo string
	if engine.downloader != nil {
		if p, found := engine.downloader.provider(record.Drama.Source); found {
			if dm, supported := providerAs[DanmakuProvider](p); supported {
				task := Task{
					DramaID:    record.Drama.ID,
					DramaTitle: record.Drama.Title,
					Chapter:    record.Chapter,
					Index:      record.Index,
				}
				if series, video, valid := dm.DanmakuIDs(task); valid {
					danmakuSource, danmakuSeries, danmakuVideo = p.Descriptor().ID, series, video
				}
			}
		}
	}
	danmakuID := danmakuVideo
	if danmakuID == "" && hasOffline {
		danmakuID = cached.EpisodeID
	}
	if danmakuID == "" {
		return plan
	}
	localFile := ""
	var danmakuCached *nativeOfflineDanmaku
	if hasOffline {
		localFile = file
		copyCached := cached
		danmakuCached = &copyCached
	}
	if plan.Session != "" {
		engine.mu.Lock()
		if choice, exists := engine.playbacks[plan.Session]; exists {
			choice.source = record.Drama.Source
			choice.danmakuID = danmakuID
			choice.danmakuFile = localFile
			choice.danmakuCached = danmakuCached
			choice.danmakuModTime = modTime
			choice.danmakuFileSize = fileSize
			choice.danmakuSource = danmakuSource
			choice.danmakuSeries = danmakuSeries
			choice.danmakuVideo = danmakuVideo
			engine.playbacks[plan.Session] = choice
		}
		engine.mu.Unlock()
	} else {
		tokenBytes := make([]byte, 24)
		if _, err := rand.Read(tokenBytes); err != nil {
			return plan
		}
		plan.Session = hex.EncodeToString(tokenBytes)
		engine.registerPlayback(plan.Session, nativePlaybackChoice{
			source:          record.Drama.Source,
			danmakuID:       danmakuID,
			danmakuFile:     localFile,
			danmakuCached:   danmakuCached,
			danmakuModTime:  modTime,
			danmakuFileSize: fileSize,
			danmakuSource:   danmakuSource,
			danmakuSeries:   danmakuSeries,
			danmakuVideo:    danmakuVideo,
			created:         time.Now(),
		}, nil)
	}
	plan.DanmakuID = danmakuID
	plan.DanmakuLocal = hasOffline
	return plan
}

func (engine *nativeEngine) nativeNextPlayback(ctx context.Context, session string) (nativePlan, error) {
	engine.mu.Lock()
	choice, exists := engine.playbacks[session]
	engine.mu.Unlock()
	if !exists {
		return nativePlan{}, errors.New("播放线路已失效，请重新解析播放")
	}
	choice.index++
	return engine.nativeOpenPlayback(ctx, choice)
}

func (engine *nativeEngine) nativeReleasePlayback(session string) {
	engine.mu.Lock()
	choice, exists := engine.playbacks[session]
	delete(engine.playbacks, session)
	stream := engine.stream
	engine.mu.Unlock()
	if exists && stream != nil && choice.streamSession != "" {
		stream.nativeRelease(choice.streamSession)
	}
}

// externalPlaybackInput 外部（Python/JS 爬虫）直接给出的上游直链、sample 级
// CENC 密钥与播放头，不经内置 provider 解析。
type externalPlaybackInput struct {
	URL       string            `json:"url"`
	CENCKey   string            `json:"cencKey"`
	Referer   string            `json:"referer"`
	UserAgent string            `json:"userAgent"`
	Headers   map[string]string `json:"headers"`
}

// nativeOpenExternalPlayback 复用原生 streamServer 起本地代理喂 mpv：
// 外部脚本回上游直链 + 分段密钥，壳侧 Go 自己拉上游、按 sample CENC 解密，
// 与内置红果 JS 同源同加密、解密口径一致。明文直链（无密钥）也走这条代理。
func (engine *nativeEngine) nativeOpenExternalPlayback(ctx context.Context, input nativeInput) (nativePlan, error) {
	if err := ctx.Err(); err != nil {
		return nativePlan{}, err
	}
	var ext externalPlaybackInput
	if len(input.External) > 0 {
		if err := json.Unmarshal(input.External, &ext); err != nil {
			return nativePlan{}, errors.New("外部播放参数无效")
		}
	}
	if strings.TrimSpace(ext.URL) == "" {
		ext.URL = strings.TrimSpace(input.URL)
	}
	if !IsProviderHTTPMediaURL(ext.URL) {
		return nativePlan{}, errors.New("站源未返回有效的播放地址")
	}
	cencKey, err := decodeMediaKey(ext.CENCKey)
	if err != nil {
		return nativePlan{}, err
	}
	media := ProviderMedia{
		URL:         ext.URL,
		Referer:     ext.Referer,
		CENCKey:     cencKey,
		Quality:     input.Quality,
		Credentials: &MediaCredentials{
			UserAgent: ext.UserAgent,
			Referer:   ext.Referer,
			Headers:   sanitizeMediaHeaders(ext.Headers),
		},
	}
	choice := nativePlaybackChoices(media, input.Quality)
	choice.source = strings.TrimSpace(input.Source)
	return engine.nativeOpenPlayback(ctx, choice)
}

// decodeMediaKey 容忍 hex(32/48/64) 与 base64(std/raw/url) 编码的 AES 密钥，
// 返回原始字节；空串表示无密钥（明文直链）。
func decodeMediaKey(encoded string) ([]byte, error) {
	encoded = strings.TrimSpace(encoded)
	if encoded == "" {
		return nil, nil
	}
	if raw, err := hex.DecodeString(encoded); err == nil &&
		(len(raw) == 16 || len(raw) == 24 || len(raw) == 32) {
		return raw, nil
	}
	for _, decoder := range []*base64.Encoding{
		base64.URLEncoding, base64.RawURLEncoding,
		base64.StdEncoding, base64.RawStdEncoding,
	} {
		if raw, err := decoder.DecodeString(encoded); err == nil &&
			(len(raw) == 16 || len(raw) == 24 || len(raw) == 32) {
			return raw, nil
		}
	}
	return nil, errors.New("CENC 密钥格式无效")
}
