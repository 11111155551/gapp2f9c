package core

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// 自动学习兼容规则：封面自动探测解密成功后，把规则记下来，
// 下次同域名封面直接按已学规则解密，不再探测、不用等人工更新。
// 规则按封面域名匹配为主、模块标识为辅，适用于所有来源的模块。
// 规则失效（解密后仍非图片）时自动重新探测并更新规则。

const learnedCoverRuleCap = 200
const learnedCoverRuleMaxKey = 64
const learnedCoverRuleMaxLimit = 1 << 20

type learnedCoverRule struct {
	Host      string    `json:"host"`
	Source    string    `json:"source,omitempty"`
	Type      string    `json:"type"` // xor | single-xor
	KeyHex    string    `json:"keyHex"`
	Limit     int       `json:"limit,omitempty"` // 0 = 全长
	LearnedAt time.Time `json:"learnedAt"`
	UpdatedAt time.Time `json:"updatedAt"`
}

type learnedCoverRuleFile struct {
	Version int                `json:"version"`
	Rules   []learnedCoverRule `json:"rules"`
}

// 仓库兼容规则：维护者在用户仓库 compat-rules.json 里实时更新，
// App 拉取后与本地学习规则合并生效，覆盖所有来源模块。
const remoteCompatRulesURL = "https://raw.githubusercontent.com/Mnyyds/guoapp/main/compat-rules.json"

// 仓库规则镜像：raw.githubusercontent 在部分网络直连不通，
// 拉不到时换 jsDelivr 镜像再试，避免规则永远到不了手机。
var remoteCompatRulesURLs = []string{
	remoteCompatRulesURL,
	"https://cdn.jsdelivr.net/gh/Mnyyds/guoapp@main/compat-rules.json",
}

// 内置种子规则：与仓库 compat-rules.json 同步的已知规则，
// 随 App 出厂。仓库拉不到、本地还没学到时也能直接适配，
// 优先级最低（本地学习/仓库规则在前）。
var bundledCompatRules = []learnedCoverRule{
	{Host: "zzzznnn.lkkwip.cn", Source: "huangguo-old", Type: "xor",
		KeyHex: "32303139797361707037353237", Limit: 100},
}
const remoteCompatRulesTTL = 6 * time.Hour
const remoteCompatRulesMaxBytes = 256 << 10

type remoteCompatRuleCache struct {
	FetchedAt time.Time            `json:"fetchedAt"`
	File      learnedCoverRuleFile `json:"file"`
}

type learnedCoverRules struct {
	path          string
	remotePath    string
	remoteURL     string
	mu            sync.Mutex
	loaded        bool
	rules         map[string]learnedCoverRule // host + "\x00" + source
	remote        map[string]learnedCoverRule
	remoteFetched time.Time
	refreshing    bool
}

func newLearnedCoverRules(directory string) *learnedCoverRules {
	return &learnedCoverRules{
		path:       filepath.Join(directory, "cover-compat-rules.json"),
		remotePath: filepath.Join(directory, "cover-compat-remote.json"),
		remoteURL:  remoteCompatRulesURL,
		rules:      map[string]learnedCoverRule{},
		remote:     map[string]learnedCoverRule{},
	}
}

func learnedRuleKey(host, source string) string {
	return host + "\x00" + source
}

func validLearnedCoverRule(rule learnedCoverRule) bool {
	if rule.Host == "" || len(rule.Host) > 253 || strings.ContainsAny(rule.Host, " \t\r\n/") {
		return false
	}
	if rule.Type != "xor" && rule.Type != "single-xor" {
		return false
	}
	key, err := hex.DecodeString(rule.KeyHex)
	if err != nil || len(key) == 0 || len(key) > learnedCoverRuleMaxKey {
		return false
	}
	if rule.Type == "single-xor" && len(key) != 1 {
		return false
	}
	return rule.Limit >= 0 && rule.Limit <= learnedCoverRuleMaxLimit
}

func (store *learnedCoverRules) loadLocked() {
	if store.loaded {
		return
	}
	store.loaded = true
	if raw, err := os.ReadFile(store.path); err == nil {
		var file learnedCoverRuleFile
		if json.Unmarshal(raw, &file) == nil && file.Version == 1 {
			for _, rule := range file.Rules {
				rule.Host = strings.ToLower(strings.TrimSpace(rule.Host))
				if validLearnedCoverRule(rule) {
					store.rules[learnedRuleKey(rule.Host, rule.Source)] = rule
				}
			}
			store.pruneLocked()
		}
	}
	if raw, err := os.ReadFile(store.remotePath); err == nil {
		var cache remoteCompatRuleCache
		if json.Unmarshal(raw, &cache) == nil && cache.File.Version == 1 {
			store.remoteFetched = cache.FetchedAt
			for _, rule := range cache.File.Rules {
				rule.Host = strings.ToLower(strings.TrimSpace(rule.Host))
				if validLearnedCoverRule(rule) {
					store.remote[learnedRuleKey(rule.Host, rule.Source)] = rule
				}
			}
		}
	}
}

func (store *learnedCoverRules) pruneLocked() {
	if len(store.rules) <= learnedCoverRuleCap {
		return
	}
	rules := make([]learnedCoverRule, 0, len(store.rules))
	for _, rule := range store.rules {
		rules = append(rules, rule)
	}
	sort.Slice(rules, func(i, j int) bool { return rules[i].UpdatedAt.After(rules[j].UpdatedAt) })
	store.rules = map[string]learnedCoverRule{}
	for _, rule := range rules[:learnedCoverRuleCap] {
		store.rules[learnedRuleKey(rule.Host, rule.Source)] = rule
	}
}

func (store *learnedCoverRules) saveLocked() {
	rules := make([]learnedCoverRule, 0, len(store.rules))
	for _, rule := range store.rules {
		rules = append(rules, rule)
	}
	sort.Slice(rules, func(i, j int) bool {
		if rules[i].Host != rules[j].Host {
			return rules[i].Host < rules[j].Host
		}
		return rules[i].Source < rules[j].Source
	})
	raw, err := json.Marshal(learnedCoverRuleFile{Version: 1, Rules: rules})
	if err != nil {
		return
	}
	directory := filepath.Dir(store.path)
	if os.MkdirAll(directory, 0700) != nil {
		return
	}
	temporary, err := os.CreateTemp(directory, ".cover-compat-*")
	if err != nil {
		return
	}
	tempName := temporary.Name()
	if _, err := temporary.Write(raw); err != nil {
		_ = temporary.Close()
		_ = os.Remove(tempName)
		return
	}
	if err := temporary.Close(); err != nil {
		_ = os.Remove(tempName)
		return
	}
	_ = os.Chmod(tempName, 0600)
	if os.Rename(tempName, store.path) != nil {
		_ = os.Remove(tempName)
	}
}

// candidates returns learned rules for a cover host: exact host+source
// first, then any rule learned for the same host from another module.
func (store *learnedCoverRules) candidates(host, source string) []learnedCoverRule {
	if store == nil || host == "" {
		return nil
	}
	store.mu.Lock()
	defer store.mu.Unlock()
	store.loadLocked()
	var result []learnedCoverRule
	seen := map[string]bool{}
	add := func(rule learnedCoverRule) {
		key := rule.Type + "\x00" + rule.KeyHex
		if !seen[key] {
			seen[key] = true
			result = append(result, rule)
		}
	}
	if rule, ok := store.rules[learnedRuleKey(host, source)]; ok {
		add(rule)
	}
	if rule, ok := store.remote[learnedRuleKey(host, source)]; ok {
		add(rule)
	}
	for _, rule := range store.rules {
		if rule.Host == host && rule.Source != source {
			add(rule)
		}
	}
	for _, rule := range store.remote {
		if rule.Host == host && rule.Source != source {
			add(rule)
		}
	}
	for _, rule := range bundledCompatRules {
		if rule.Host == host {
			add(rule)
		}
	}
	return result
}

func (store *learnedCoverRules) learn(rule learnedCoverRule) {
	if store == nil {
		return
	}
	rule.Host = strings.ToLower(strings.TrimSpace(rule.Host))
	if !validLearnedCoverRule(rule) {
		return
	}
	store.mu.Lock()
	defer store.mu.Unlock()
	store.loadLocked()
	key := learnedRuleKey(rule.Host, rule.Source)
	now := time.Now()
	if existing, ok := store.rules[key]; ok {
		if existing.Type == rule.Type && existing.KeyHex == rule.KeyHex && existing.Limit == rule.Limit {
			return // 已学过同一条，不重复写盘
		}
		rule.LearnedAt = existing.LearnedAt
	}
	if rule.LearnedAt.IsZero() {
		rule.LearnedAt = now
	}
	rule.UpdatedAt = now
	store.rules[key] = rule
	store.pruneLocked()
	store.saveLocked()
}

func (store *learnedCoverRules) forget(host, source string) {
	if store == nil {
		return
	}
	store.mu.Lock()
	defer store.mu.Unlock()
	store.loadLocked()
	if _, ok := store.rules[learnedRuleKey(host, source)]; !ok {
		return
	}
	delete(store.rules, learnedRuleKey(host, source))
	store.saveLocked()
}

func coverImageKind(data []byte) string {
	switch {
	case len(data) >= 3 && data[0] == 0xff && data[1] == 0xd8 && data[2] == 0xff:
		return "jpeg"
	case len(data) >= 8 && data[0] == 0x89 && string(data[1:4]) == "PNG":
		return "png"
	case len(data) >= 6 && (string(data[:6]) == "GIF87a" || string(data[:6]) == "GIF89a"):
		return "gif"
	case len(data) >= 12 && string(data[:4]) == "RIFF" && string(data[8:12]) == "WEBP":
		return "webp"
	}
	return ""
}

// applyLearnedCoverRule decrypts with a learned rule and only accepts a
// result that is a real image (header magic + tail marker), so a wrong
// or stale rule can never poison the cover cache.
func applyLearnedCoverRule(data []byte, rule learnedCoverRule) ([]byte, bool) {
	key, err := hex.DecodeString(rule.KeyHex)
	if err != nil || len(key) == 0 {
		return nil, false
	}
	var image []byte
	var ok bool
	switch rule.Type {
	case "xor":
		image, ok = nativeDecodeXORWithKey(data, key, rule.Limit)
	case "single-xor":
		if len(key) != 1 || len(data) <= 16 || data[0] != key[0] {
			return nil, false
		}
		image, ok = nativeDecodeSingleByteXORCover(data)
	default:
		return nil, false
	}
	if !ok || !nativeIsCoverImage(image) {
		return nil, false
	}
	if kind := coverImageKind(image); kind != "" && !validProbedCoverTail(image, kind) {
		return nil, false
	}
	return image, true
}

// decodeCoverCompat is the auto-compat chain for a non-image cover body:
// learned rule (fast path) -> module-declared rule -> generic probe.
// A probe/declared success is learned for the cover host so the next
// cover from the same host skips probing and the module JS call.
func (cache *nativeCoverCache) decodeCoverCompat(ctx context.Context, source, address string, data []byte) ([]byte, bool) {
	host := ""
	if parsed, err := url.Parse(address); err == nil {
		host = strings.ToLower(parsed.Hostname())
	}
	learned := cache.compat.candidates(host, source)
	for _, rule := range learned {
		if image, ok := applyLearnedCoverRule(data, rule); ok {
			return image, true
		}
	}
	declared, _ := cache.coverDecryptRules(ctx, source, address)
	decrypts := append(append([]CoverDecrypt(nil), coverDecryptRulesFromContext(ctx)...), declared...)
	for index := range decrypts {
		rule := &decrypts[index]
		image, ok := nativeDecodeDeclaredCover(data, rule)
		if !ok {
			continue
		}
		if rule.Type == "xor" && host != "" {
			// 学下声明规则，下次同域名直接走快速路径。
			for _, key := range [][]byte{rule.keyBytes, rule.altKeyBytes} {
				if len(key) == 0 || len(key) > learnedCoverRuleMaxKey {
					continue
				}
				limit := rule.Limit
				if limit > learnedCoverRuleMaxLimit {
					limit = 0
				}
				candidate := learnedCoverRule{
					Host: host, Source: source, Type: "xor",
					KeyHex: hex.EncodeToString(key), Limit: limit,
				}
				if _, valid := applyLearnedCoverRule(data, candidate); valid {
					cache.compat.learn(candidate)
					break
				}
			}
		}
		return image, true
	}
	if image, key, ok := nativeDecodeSingleByteXORCoverWithRule(data); ok {
		if host != "" {
			cache.compat.learn(learnedCoverRule{
				Host: host, Source: source, Type: "single-xor",
				KeyHex: hex.EncodeToString([]byte{key}),
			})
		}
		return image, true
	}
	if image, key, limit, ok := nativeDecodeRepeatingXORProbeWithRule(data); ok {
		if host != "" {
			if limit >= len(data) || limit > learnedCoverRuleMaxLimit {
				limit = 0 // 全长加密
			}
			cache.compat.learn(learnedCoverRule{
				Host: host, Source: source, Type: "xor",
				KeyHex: hex.EncodeToString(key), Limit: limit,
			})
		}
		return image, true
	}
	// 已学规则失效且重新探测也失败：删掉失效规则，避免每次都先撞它。
	for _, rule := range learned {
		cache.compat.forget(rule.Host, rule.Source)
	}
	return nil, false
}

// refreshRemote 拉取仓库兼容规则（小文件、6 小时缓存、失败静默用缓存）。
// 只在引擎初始化时后台调用一次，不阻塞启动与滚动，不偷跑流量。
func (store *learnedCoverRules) refreshRemote(client *http.Client) {
	if store == nil || client == nil || store.remoteURL == "" {
		return
	}
	store.mu.Lock()
	store.loadLocked()
	if store.refreshing || time.Since(store.remoteFetched) < remoteCompatRulesTTL {
		store.mu.Unlock()
		return
	}
	store.refreshing = true
	store.mu.Unlock()
	defer func() {
		store.mu.Lock()
		store.refreshing = false
		store.mu.Unlock()
	}()
	// 主源拉不到换镜像源；测试注入的 remoteURL 优先且只试它。
	urls := remoteCompatRulesURLs
	if store.remoteURL != "" && store.remoteURL != remoteCompatRulesURL {
		urls = []string{store.remoteURL}
	}
	var file learnedCoverRuleFile
	fetched := false
	for _, address := range urls {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
		if err != nil {
			cancel()
			continue
		}
		request.Header.Set("User-Agent", UserAgent)
		response, err := client.Do(request)
		if err != nil {
			cancel()
			continue
		}
		raw, readErr := io.ReadAll(io.LimitReader(response.Body, remoteCompatRulesMaxBytes+1))
		_ = response.Body.Close()
		cancel()
		if response.StatusCode != http.StatusOK || readErr != nil || len(raw) > remoteCompatRulesMaxBytes {
			continue
		}
		if json.Unmarshal(raw, &file) != nil || file.Version != 1 {
			continue // 坏规则文件不生效、不崩溃，换源或用缓存
		}
		fetched = true
		break
	}
	if !fetched {
		return
	}
	remote := map[string]learnedCoverRule{}
	for _, rule := range file.Rules {
		rule.Host = strings.ToLower(strings.TrimSpace(rule.Host))
		if validLearnedCoverRule(rule) && len(remote) < learnedCoverRuleCap {
			remote[learnedRuleKey(rule.Host, rule.Source)] = rule
		}
	}
	now := time.Now()
	store.mu.Lock()
	store.remote = remote
	store.remoteFetched = now
	store.mu.Unlock()
	cacheRaw, err := json.Marshal(remoteCompatRuleCache{FetchedAt: now, File: file})
	if err != nil {
		return
	}
	directory := filepath.Dir(store.remotePath)
	if os.MkdirAll(directory, 0700) != nil {
		return
	}
	temporary, err := os.CreateTemp(directory, ".cover-compat-remote-*")
	if err != nil {
		return
	}
	tempName := temporary.Name()
	if _, err := temporary.Write(cacheRaw); err != nil {
		_ = temporary.Close()
		_ = os.Remove(tempName)
		return
	}
	if temporary.Close() != nil || os.Rename(tempName, store.remotePath) != nil {
		_ = os.Remove(tempName)
	}
}

// exportJSON 导出本地已学规则（与仓库 compat-rules.json 同格式），
// 用户可发给维护者写回仓库，其他人的 App 拉到后自动适配。
// App 内不保存仓库密钥，不直接写回仓库。
func (store *learnedCoverRules) exportJSON() (string, int) {
	if store == nil {
		return "{\"version\":1,\"rules\":[]}", 0
	}
	store.mu.Lock()
	defer store.mu.Unlock()
	store.loadLocked()
	rules := make([]learnedCoverRule, 0, len(store.rules))
	for _, rule := range store.rules {
		rules = append(rules, rule)
	}
	sort.Slice(rules, func(i, j int) bool {
		if rules[i].Host != rules[j].Host {
			return rules[i].Host < rules[j].Host
		}
		return rules[i].Source < rules[j].Source
	})
	raw, err := json.MarshalIndent(learnedCoverRuleFile{Version: 1, Rules: rules}, "", "  ")
	if err != nil {
		return "{\"version\":1,\"rules\":[]}", 0
	}
	return string(raw), len(rules)
}
