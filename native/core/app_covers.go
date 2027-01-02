package core

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"hash/crc32"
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

const nativeCoverMaxBytes = 20 << 20
const nativeCoverCacheBytes = 256 << 20
const nativeCoverCacheEntries = 2000
const nativeCoverMemoryBytes = 32 << 20
const nativeCoverMemoryEntries = 128
const nativeCoverTTL = 30 * 24 * time.Hour

type nativeCoverEntry struct {
	size      int64
	updatedAt time.Time
	usedAt    time.Time
	heic      bool
	heicKnown bool
}

type nativeCoverCall struct {
	done  chan struct{}
	path  string
	err   error
	rules []CoverDecrypt
}

type nativeMemoryCover struct {
	data   []byte
	usedAt time.Time
}

type nativeMemoryCoverCall struct {
	done  chan struct{}
	data  []byte
	err   error
	rules []CoverDecrypt
}

type nativeCoverCache struct {
	directory     string
	downloader    *Downloader
	compat        *learnedCoverRules
	mu            sync.RWMutex
	scanMu        sync.Mutex
	scanned       bool
	dirReady      bool
	entries       map[string]nativeCoverEntry
	pending       map[string]*nativeCoverCall
	memory        map[string]nativeMemoryCover
	memoryPending map[string]*nativeMemoryCoverCall
	memorySize    int64
	slots         chan struct{}
	repairSlots   chan struct{}
	repairs       map[string]*nativeCoverRepair
	size          int64
	limit         int64
}

func (cache *nativeCoverCache) coverPath(key string, heic bool) string {
	if heic {
		return filepath.Join(cache.directory, key+".heic")
	}
	return filepath.Join(cache.directory, key+".img")
}

func newNativeCoverCache(directory string, downloader *Downloader) *nativeCoverCache {
	return &nativeCoverCache{
		directory: filepath.Join(directory, "covers-v1"), downloader: downloader,
		compat:  newLearnedCoverRules(directory),
		entries: map[string]nativeCoverEntry{}, pending: map[string]*nativeCoverCall{},
		memory: map[string]nativeMemoryCover{}, memoryPending: map[string]*nativeMemoryCoverCall{},
		slots: make(chan struct{}, 8), limit: nativeCoverCacheBytes,
		repairSlots: make(chan struct{}, 2), repairs: map[string]*nativeCoverRepair{},
	}
}

func (cache *nativeCoverCache) scan() {
	cache.scanMu.Lock()
	defer cache.scanMu.Unlock()
	cache.mu.RLock()
	if cache.scanned {
		cache.mu.RUnlock()
		return
	}
	cache.mu.RUnlock()
	files, err := os.ReadDir(cache.directory)
	if err != nil {
		cache.mu.Lock()
		cache.scanned = true
		cache.mu.Unlock()
		return
	}
	hasV2 := false
	hasV3 := false
	for _, file := range files {
		if file.Name() == ".v2" && !file.IsDir() {
			hasV2 = true
		}
		if file.Name() == ".v3" && !file.IsDir() {
			hasV3 = true
		}
	}
	scanned := make(map[string]nativeCoverEntry, len(files))
	var legacyImgKeys []string
	for _, file := range files {
		name := file.Name()
		if name == ".v2" || name == ".v3" {
			continue
		}
		if strings.HasPrefix(name, ".decode-") && !file.IsDir() {
			if info, err := file.Info(); err == nil && time.Since(info.ModTime()) > time.Hour {
				_ = os.Remove(filepath.Join(cache.directory, name))
			}
			continue
		}
		if file.IsDir() {
			continue
		}
		heic := false
		key, valid := strings.CutSuffix(name, ".img")
		if !valid {
			key, valid = strings.CutSuffix(name, ".heic")
			heic = valid
		}
		if !valid || len(key) != 64 {
			continue
		}
		if _, err := hex.DecodeString(key); err != nil {
			continue
		}
		info, err := file.Info()
		if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > nativeCoverMaxBytes {
			continue
		}
		entry := nativeCoverEntry{
			size:      info.Size(),
			updatedAt: info.ModTime(),
			usedAt:    info.ModTime(),
			heic:      heic,
			heicKnown: heic || hasV2,
		}
		scanned[key] = entry
		if !entry.heicKnown {
			legacyImgKeys = append(legacyImgKeys, key)
		}
	}
	if !hasV3 {
		// 一次性毒化缓存清理：旧版本可能把加密/非图片字节当封面
		// 落盘，之后一直命中坏缓存显示占位图。逐个验文件头，
		// 非图片的删掉，下次进入自动重新拉取解密。
		for key, entry := range scanned {
			filePath := cache.coverPath(key, entry.heic)
			header := make([]byte, 256)
			file, err := os.Open(filePath)
			if err != nil {
				delete(scanned, key)
				continue
			}
			count, _ := file.Read(header)
			_ = file.Close()
			if !nativeIsCoverImage(header[:count]) {
				_ = os.Remove(filePath)
				delete(scanned, key)
			}
		}
		if file, err := os.OpenFile(filepath.Join(cache.directory, ".v3"), os.O_CREATE|os.O_WRONLY, 0600); err == nil {
			_ = file.Close()
		}
	}
	cache.mu.Lock()
	if !cache.scanned {
		cache.dirReady = true
		for key, entry := range scanned {
			if _, exists := cache.entries[key]; !exists {
				cache.entries[key] = entry
				cache.size += entry.size
			}
		}
		cache.scanned = true
	}
	evicted := cache.collectPruneLocked("")
	cache.mu.Unlock()
	cache.removeFiles(evicted)
	if !hasV2 {
		cache.migrateLegacyHEIC(legacyImgKeys)
	}
}

func (cache *nativeCoverCache) promoteLegacyHEIC(key, imgPath string) bool {
	heicPath := cache.coverPath(key, true)
	if os.Rename(imgPath, heicPath) == nil {
		return true
	}
	_, err := os.Stat(heicPath)
	return err == nil
}

func (cache *nativeCoverCache) migrateLegacyHEIC(keys []string) {
	for _, key := range keys {
		imgPath := cache.coverPath(key, false)
		heic, err := probeHEICFile(imgPath)
		if err != nil {
			continue
		}
		if heic && !cache.promoteLegacyHEIC(key, imgPath) {
			continue
		}
		cache.mu.Lock()
		if entry, exists := cache.entries[key]; exists && !entry.heicKnown {
			entry.heic = heic
			entry.heicKnown = true
			cache.entries[key] = entry
		}
		cache.mu.Unlock()
	}
	if file, err := os.OpenFile(filepath.Join(cache.directory, ".v2"), os.O_CREATE|os.O_WRONLY, 0600); err == nil {
		_ = file.Close()
	}
}

func probeHEICFile(filePath string) (bool, error) {
	file, err := os.Open(filePath)
	if err != nil {
		return false, err
	}
	var header [256]byte
	count, err := file.Read(header[:])
	_ = file.Close()
	if err != nil && !errors.Is(err, io.EOF) {
		return false, err
	}
	return isHEICImage(header[:count]), nil
}

func (cache *nativeCoverCache) isHEIC(key, filePath string) (bool, error) {
	cache.mu.RLock()
	if entry, found := cache.entries[key]; found && entry.heicKnown {
		heic := entry.heic
		cache.mu.RUnlock()
		return heic, nil
	}
	cache.mu.RUnlock()
	heic, err := probeHEICFile(filePath)
	if err != nil {
		return false, err
	}
	cache.mu.Lock()
	if entry, found := cache.entries[key]; found && (!heic || entry.heic) {
		entry.heic = heic
		entry.heicKnown = true
		cache.entries[key] = entry
	}
	cache.mu.Unlock()
	return heic, nil
}

func coverKeyDigest(source, cover, referer string) string {
	hasher := sha256.New()
	_, _ = io.WriteString(hasher, source)
	var sep [1]byte
	_, _ = hasher.Write(sep[:])
	_, _ = io.WriteString(hasher, cover)
	_, _ = hasher.Write(sep[:])
	_, _ = io.WriteString(hasher, referer)
	var sum [sha256.Size]byte
	hasher.Sum(sum[:0])
	return hex.EncodeToString(sum[:])
}

func (cache *nativeCoverCache) coverKey(drama LibraryDrama) (string, string, string, bool) {
	if drama.Cover == "" {
		return "", "", "", false
	}
	cover := cache.downloader.repairCover(drama)
	address, err := url.Parse(cover)
	if err != nil || !ValidNativeCoverURL(address) {
		return "", "", "", false
	}
	source := canonicalProviderSource(drama.Source)
	if source == "" {
		source = SourceFromDramaID(drama.ID)
	}
	referer := nativeCoverReferer(cache.downloader, source, cover)
	return coverKeyDigest(source, cover, referer), cover, referer, true
}

func (cache *nativeCoverCache) cachedPaths(dramas []LibraryDrama) map[string]string {
	if cache == nil || cache.downloader == nil || len(dramas) == 0 {
		return nil
	}
	now := time.Now()
	type coverCandidate struct {
		resultKey string
		cacheKey  string
	}
	cache.mu.RLock()
	scanned := cache.scanned
	if scanned && len(cache.entries) == 0 {
		cache.mu.RUnlock()
		return nil
	}
	var repairOverrides map[string]string
	if len(cache.repairs) > 0 {
		for _, drama := range dramas {
			if drama.ID == "" {
				continue
			}
			if repair := cache.repairs[drama.ID]; repair != nil && repair.address != "" {
				if repairOverrides == nil {
					repairOverrides = make(map[string]string, 4)
				}
				repairOverrides[drama.ID] = repair.address
			}
		}
	}
	cache.mu.RUnlock()

	type sourceMeta struct {
		incognito bool
		refererFn CoverRefererProvider
		baseRef   string
	}
	var lastSource string
	var lastMeta sourceMeta
	var sourceCache map[string]sourceMeta
	lookupSource := func(source string) sourceMeta {
		if source == lastSource && lastSource != "" {
			return lastMeta
		}
		if sourceCache != nil {
			if meta, ok := sourceCache[source]; ok {
				lastSource, lastMeta = source, meta
				return meta
			}
		}
		meta := sourceMeta{incognito: cache.downloader.isIncognito(source)}
		if !meta.incognito {
			if p, ok := cache.downloader.provider(source); ok {
				if rp, ok := providerAs[CoverRefererProvider](p); ok {
					meta.refererFn = rp
				}
			}
			if meta.refererFn == nil {
				meta.baseRef = cache.downloader.providerBaseURL(source) + "/"
			}
		}
		if lastSource != "" {
			if sourceCache == nil {
				sourceCache = make(map[string]sourceMeta, 4)
				sourceCache[lastSource] = lastMeta
			}
			sourceCache[source] = meta
		}
		lastSource, lastMeta = source, meta
		return meta
	}

	candidates := make([]coverCandidate, 0, len(dramas))
	hasher := sha256.New()
	var sep [1]byte
	var sum [sha256.Size]byte
	for _, drama := range dramas {
		if drama.ID == "" || drama.Cover == "" {
			continue
		}
		source := canonicalProviderSource(drama.Source)
		if source == "" {
			source = SourceFromDramaID(drama.ID)
		}
		meta := lookupSource(source)
		if meta.incognito {
			continue
		}
		originalCover := drama.Cover
		if repairOverrides != nil {
			if repaired, ok := repairOverrides[drama.ID]; ok {
				drama.Cover = repaired
			}
		}
		cover := cache.downloader.repairCover(drama)
		address, err := url.Parse(cover)
		if err != nil || !ValidNativeCoverURL(address) {
			continue
		}
		referer := meta.baseRef
		if meta.refererFn != nil {
			referer = meta.refererFn.CoverReferer(cover)
		}
		hasher.Reset()
		_, _ = io.WriteString(hasher, source)
		_, _ = hasher.Write(sep[:])
		_, _ = io.WriteString(hasher, cover)
		_, _ = hasher.Write(sep[:])
		_, _ = io.WriteString(hasher, referer)
		hasher.Sum(sum[:0])
		candidates = append(candidates, coverCandidate{
			resultKey: drama.ID + "\x00" + originalCover,
			cacheKey:  hex.EncodeToString(sum[:]),
		})
	}
	if len(candidates) == 0 {
		return nil
	}

	var result map[string]string
	var needProbe []coverCandidate
	var needStat []coverCandidate
	dirPrefix := cache.directory + string(os.PathSeparator)

	cache.mu.RLock()
	scanned = cache.scanned
	for _, cand := range candidates {
		entry, found := cache.entries[cand.cacheKey]
		if !found {
			if !scanned {
				needStat = append(needStat, cand)
			}
			continue
		}
		age := now.Sub(entry.updatedAt)
		if age < 0 || age >= nativeCoverTTL {
			continue
		}
		if !entry.heicKnown {
			needProbe = append(needProbe, cand)
			continue
		}
		if entry.heic {
			continue
		}
		if result == nil {
			result = make(map[string]string, min(len(candidates), 64))
		}
		result[cand.resultKey] = dirPrefix + cand.cacheKey + ".img"
	}
	cache.mu.RUnlock()

	if len(needProbe) > 0 || len(needStat) > 0 {
		type probedUpdate struct {
			key   string
			entry nativeCoverEntry
			drop  bool
		}
		updates := make([]probedUpdate, 0, len(needProbe)+len(needStat))
		for _, cand := range needProbe {
			filePath := dirPrefix + cand.cacheKey + ".img"
			heic, err := probeHEICFile(filePath)
			if err != nil {
				if _, heicErr := os.Stat(cache.coverPath(cand.cacheKey, true)); heicErr == nil {
					updates = append(updates, probedUpdate{
						key:   cand.cacheKey,
						entry: nativeCoverEntry{heic: true, heicKnown: true, usedAt: now},
					})
				} else {
					updates = append(updates, probedUpdate{key: cand.cacheKey, drop: true})
				}
				continue
			}
			if heic && !cache.promoteLegacyHEIC(cand.cacheKey, filePath) {
				continue
			}
			updates = append(updates, probedUpdate{
				key:   cand.cacheKey,
				entry: nativeCoverEntry{heic: heic, heicKnown: true, usedAt: now},
			})
			if !heic {
				if result == nil {
					result = make(map[string]string, 16)
				}
				result[cand.resultKey] = filePath
			}
		}
		for _, cand := range needStat {
			filePath := dirPrefix + cand.cacheKey + ".img"
			info, err := os.Stat(filePath)
			if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > nativeCoverMaxBytes {
				continue
			}
			age := now.Sub(info.ModTime())
			if age < 0 || age >= nativeCoverTTL {
				continue
			}
			heic, err := probeHEICFile(filePath)
			if err != nil {
				continue
			}
			if heic && !cache.promoteLegacyHEIC(cand.cacheKey, filePath) {
				continue
			}
			updates = append(updates, probedUpdate{
				key: cand.cacheKey,
				entry: nativeCoverEntry{
					size:      info.Size(),
					updatedAt: info.ModTime(),
					usedAt:    now,
					heic:      heic,
					heicKnown: true,
				},
			})
			if !heic {
				if result == nil {
					result = make(map[string]string, 16)
				}
				result[cand.resultKey] = filePath
			}
		}
		if len(updates) > 0 {
			cache.mu.Lock()
			for _, u := range updates {
				if u.drop {
					if current, still := cache.entries[u.key]; still && !current.heicKnown {
						delete(cache.entries, u.key)
						cache.size -= current.size
					}
					continue
				}
				if existing, exists := cache.entries[u.key]; exists {
					if !existing.heicKnown {
						existing.heic = u.entry.heic
						existing.heicKnown = true
						existing.usedAt = u.entry.usedAt
						cache.entries[u.key] = existing
					}
				} else if u.entry.size > 0 {
					cache.entries[u.key] = u.entry
					cache.size += u.entry.size
				}
			}
			cache.mu.Unlock()
		}
	}
	return result
}

func nativeCoverReferer(downloader *Downloader, source, address string) string {
	if p, ok := downloader.provider(source); ok {
		if referer, ok := providerAs[CoverRefererProvider](p); ok {
			return referer.CoverReferer(address)
		}
	}
	return downloader.providerBaseURL(source) + "/"
}

func ValidNativeCoverURL(address *url.URL) bool {
	return address != nil && (address.Scheme == "https" || address.Scheme == "http") && address.Hostname() != "" && address.User == nil
}

func (cache *nativeCoverCache) loadAddress(ctx context.Context, drama LibraryDrama, force bool) (string, string, error) {
	var hgxRules []CoverDecrypt
	var hgxReferer string
	if realURL, referer, rules, ok := parseHgxPicCover(drama.Cover); ok {
		drama.Cover, hgxReferer, hgxRules = realURL, referer, rules
	}
	drama.Cover = cache.downloader.repairCover(drama)
	address, err := url.Parse(drama.Cover)
	if err != nil || !ValidNativeCoverURL(address) {
		return "", "", errors.New("海报地址无效")
	}
	source := canonicalProviderSource(drama.Source)
	if source == "" {
		source = SourceFromDramaID(drama.ID)
	}
	referer := nativeCoverReferer(cache.downloader, source, drama.Cover)
	if hgxReferer != "" {
		referer = hgxReferer
	}
	key := coverKeyDigest(source, drama.Cover, referer)
	cache.mu.RLock()
	entry, found := cache.entries[key]
	scanned := cache.scanned
	cache.mu.RUnlock()
	fallback := ""
	if found {
		filePath := cache.coverPath(key, entry.heic)
		if info, err := os.Stat(filePath); err == nil && info.Mode().IsRegular() && info.Size() == entry.size {
			now := time.Now()
			age := now.Sub(entry.updatedAt)
			cache.mu.Lock()
			if current, still := cache.entries[key]; still {
				current.usedAt = now
				cache.entries[key] = current
			}
			cache.mu.Unlock()
			if !force && age >= 0 && age < nativeCoverTTL {
				return filePath, key, nil
			}
			if !force {
				fallback = filePath
			}
		} else {
			cache.mu.Lock()
			if current, still := cache.entries[key]; still {
				delete(cache.entries, key)
				cache.size -= current.size
			}
			cache.mu.Unlock()
		}
	} else if !scanned {
		for _, candidateHEIC := range [2]bool{false, true} {
			filePath := cache.coverPath(key, candidateHEIC)
			info, err := os.Stat(filePath)
			if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > nativeCoverMaxBytes {
				continue
			}
			now := time.Now()
			age := now.Sub(info.ModTime())
			cache.mu.Lock()
			if _, exists := cache.entries[key]; !exists {
				cache.entries[key] = nativeCoverEntry{
					size:      info.Size(),
					updatedAt: info.ModTime(),
					usedAt:    now,
					heic:      candidateHEIC,
					heicKnown: candidateHEIC,
				}
				cache.size += info.Size()
			}
			cache.mu.Unlock()
			if !force && age >= 0 && age < nativeCoverTTL {
				return filePath, key, nil
			}
			if !force {
				fallback = filePath
			}
			break
		}
	}
	cache.mu.Lock()
	call := cache.pending[key]
	if call == nil {
		if len(cache.pending) >= 256 {
			cache.mu.Unlock()
			return "", "", errors.New("海报正在加载，请稍后重试")
		}
		call = &nativeCoverCall{done: make(chan struct{}), rules: hgxRules}
		cache.pending[key] = call
		go cache.fetch(key, source, drama, referer, fallback, call)
	}
	cache.mu.Unlock()
	select {
	case <-ctx.Done():
		return "", "", ctx.Err()
	case <-call.done:
		return call.path, key, call.err
	}
}

func (cache *nativeCoverCache) writeCoverFile(filePath string, data []byte) error {
	cache.mu.Lock()
	ready := cache.dirReady
	cache.mu.Unlock()
	if !ready {
		if err := os.MkdirAll(cache.directory, 0700); err != nil {
			return err
		}
		cache.mu.Lock()
		cache.dirReady = true
		cache.mu.Unlock()
	}
	temporary, err := os.CreateTemp(cache.directory, ".cover-write-*")
	if err != nil {
		if mkErr := os.MkdirAll(cache.directory, 0700); mkErr != nil {
			return mkErr
		}
		temporary, err = os.CreateTemp(cache.directory, ".cover-write-*")
		if err != nil {
			return err
		}
	}
	tempName := temporary.Name()
	_, writeErr := temporary.Write(data)
	closeErr := temporary.Close()
	if writeErr != nil {
		_ = os.Remove(tempName)
		return writeErr
	}
	if closeErr != nil {
		_ = os.Remove(tempName)
		return closeErr
	}
	if err := os.Rename(tempName, filePath); err != nil {
		_ = os.Remove(tempName)
		return err
	}
	return nil
}

func (cache *nativeCoverCache) fetch(key, source string, drama LibraryDrama, referer, fallback string, call *nativeCoverCall) {
	ctx, cancel := context.WithTimeout(withCoverDecryptRules(withProxySource(context.Background(), source), call.rules), 25*time.Second)
	defer cancel()
	var data []byte
	var err error
	select {
	case cache.slots <- struct{}{}:
		data, err = cache.download(ctx, source, drama.Cover, referer)
		<-cache.slots
	case <-ctx.Done():
		err = ctx.Err()
	}
	var filePath string
	heic := false
	if err == nil {
		heic = isHEICImage(data)
		filePath = cache.coverPath(key, heic)
		err = cache.writeCoverFile(filePath, data)
	}
	if err != nil && fallback != "" {
		if _, statErr := os.Stat(fallback); statErr == nil {
			call.path, err = fallback, nil
		}
	}
	var evicted []string
	var oldAltPath string
	cache.mu.Lock()
	if err == nil && call.path == "" {
		if prev, exists := cache.entries[key]; exists {
			cache.size -= prev.size
			if prev.heic != heic {
				oldAltPath = cache.coverPath(key, prev.heic)
			}
		}
		now := time.Now()
		cache.entries[key] = nativeCoverEntry{
			size:      int64(len(data)),
			updatedAt: now,
			usedAt:    now,
			heic:      heic,
			heicKnown: true,
		}
		cache.size += int64(len(data))
		evicted = cache.collectPruneLocked(key)
		call.path = filePath
	}
	call.err = err
	delete(cache.pending, key)
	close(call.done)
	cache.mu.Unlock()
	if oldAltPath != "" {
		_ = os.Remove(oldAltPath)
	}
	cache.removeFiles(evicted)
	if err != nil {
		cache.downloader.recordDiagnostic(diagnosticEvent{Event: "cover_failed", Source: source, DramaID: drama.ID, Message: err.Error()})
	}
}

// coverHeadersFor returns module-declared cover request headers (manifest
// coverHeaders), already validated at manifest parse time.
func (cache *nativeCoverCache) coverHeadersFor(source string) map[string]string {
	if cache.downloader == nil || source == "" {
		return nil
	}
	provider, ok := cache.downloader.provider(source)
	if !ok {
		return nil
	}
	return provider.Descriptor().CoverHeaders
}

// download fetches a cover with the module's declared headers first. On an
// anti-hotlink style failure (401/403/404/429 or a non-image body) it retries
// with the cover origin as Referer, then with no Referer, so modules whose
// image CDN checks Referer differently from their API base still load.
func (cache *nativeCoverCache) download(ctx context.Context, source, address, referer string) ([]byte, error) {
	declared := cache.coverHeadersFor(source)
	first := referer
	for name, value := range declared {
		if strings.EqualFold(name, "Referer") {
			first = value
		}
	}
	referers := []string{first}
	if parsed, err := url.Parse(address); err == nil && parsed.Host != "" {
		origin := parsed.Scheme + "://" + parsed.Host + "/"
		if origin != first {
			referers = append(referers, origin)
		}
	}
	if first != "" {
		referers = append(referers, "")
	}
	var lastErr error
	// 瞬时失败（超时/连接重置/5xx/429）自动重试：列表里几张封面
	// 因网络抖动或并发排队失败时，不再一张失败就一直占位。
	for attempt := 0; attempt < 3; attempt++ {
		for index, candidate := range referers {
			data, err := cache.downloadOnce(ctx, source, address, candidate, declared)
			if err == nil {
				return data, nil
			}
			lastErr = err
			if ctx.Err() != nil {
				return nil, err
			}
			if index < len(referers)-1 && coverRetryableError(err) {
				continue
			}
			break
		}
		if attempt == 2 || !coverTransientError(lastErr) {
			break
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Duration(400<<attempt) * time.Millisecond):
		}
	}
	return nil, lastErr
}

func coverTransientError(err error) bool {
	if err == nil {
		return false
	}
	message := err.Error()
	for _, marker := range []string{
		"HTTP 429", "HTTP 500", "HTTP 502", "HTTP 503", "HTTP 504",
		"未返回有效海报", "timeout", "Timeout", "deadline",
		"connection reset", "connection refused", "EOF", "broken pipe",
		"no such host", "temporary failure",
	} {
		if strings.Contains(message, marker) {
			return true
		}
	}
	return false
}

func coverRetryableError(err error) bool {
	message := err.Error()
	for _, marker := range []string{"HTTP 401", "HTTP 403", "HTTP 404", "HTTP 429", "未返回有效海报"} {
		if strings.Contains(message, marker) {
			return true
		}
	}
	return false
}

func (cache *nativeCoverCache) downloadOnce(ctx context.Context, source, address, referer string, declared map[string]string) ([]byte, error) {
	request, err := http.NewRequestWithContext(context.WithValue(ctx, nativeCoverNetworkKey{}, true), http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", UserAgent)
	if referer != "" {
		request.Header.Set("Referer", referer)
	}
	request.Header.Set("Accept", "image/webp,image/jpeg,image/png,image/gif,*/*;q=0.5")
	request.Header.Set("Sec-Fetch-Mode", "no-cors")
	request.Header.Set("Sec-Fetch-Dest", "image")
	for name, value := range declared {
		if strings.EqualFold(name, "Referer") {
			continue // referer variant is chosen by download()
		}
		request.Header.Set(name, value)
	}
	client := *cache.downloader.client
	client.CheckRedirect = func(request *http.Request, via []*http.Request) error {
		if len(via) >= 5 || !ValidNativeCoverURL(request.URL) {
			return errors.New("海报重定向地址无效")
		}
		if referer != "" {
			request.Header.Set("Referer", referer)
		} else {
			request.Header.Del("Referer")
		}
		return nil
	}
	response, err := client.Do(request)
	if err != nil {
		if shouldResetOnTransportError(ctx, err) {
			cache.downloader.resetClientConnections(cache.downloader.client)
		}
		return nil, err
	}
	if response.StatusCode != http.StatusOK {
		response.Body.Close()
		return nil, fmt.Errorf("海报请求失败：HTTP %d", response.StatusCode)
	}
	if response.ContentLength > nativeCoverMaxBytes {
		response.Body.Close()
		return nil, errors.New("海报文件过大")
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, nativeCoverMaxBytes+1))
	response.Body.Close()
	if err != nil {
		return nil, err
	}
	if len(data) > nativeCoverMaxBytes {
		return nil, errors.New("海报文件过大")
	}
	if nativeIsCoverImage(data) {
		return data, nil
	}
	if image, ok := cache.decodeCoverCompat(ctx, source, address, data); ok {
		return image, nil
	}
	// 解密规则本身出错（key 格式等）也不能掐断换 Referer 重试链：
	// 统一报可重试的无效海报，让 download() 继续试其它 Referer。
	return nil, errors.New("站源未返回有效海报")
}

func (cache *nativeCoverCache) coverDecryptRules(ctx context.Context, source, address string) ([]CoverDecrypt, error) {
	if cache.downloader == nil || source == "" {
		return nil, nil
	}
	provider, ok := cache.downloader.provider(source)
	if !ok {
		return nil, nil
	}
	rules := append([]CoverDecrypt(nil), provider.Descriptor().CoverDecrypt...)
	if decryptor, ok := providerAs[CoverDecryptProvider](provider); ok {
		declared, err := decryptor.CoverDecrypt(ctx, address)
		if err != nil && len(rules) == 0 {
			return nil, err
		}
		rules = append(rules, declared...)
	}
	return rules, nil
}

func nativeDecodeCover(data []byte) []byte {
	return nativeDecodeCoverWith(data, nil)
}

func nativeDecodeCoverWith(data []byte, decrypts []CoverDecrypt) []byte {
	if nativeIsCoverImage(data) {
		return data
	}
	for index := range decrypts {
		if image, ok := nativeDecodeDeclaredCover(data, &decrypts[index]); ok {
			return image
		}
	}
	if image, ok := nativeDecodeSingleByteXORCover(data); ok {
		return image
	}
	if image, ok := nativeDecodeRepeatingXORProbe(data); ok {
		return image
	}
	return data
}

func nativeDecodeDeclaredCover(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	if decrypt == nil || len(data) == 0 {
		return nil, false
	}
	rule := decrypt
	if (rule.Type == "aes-cbc" || rule.Type == "aes-ecb") && rule.block == nil ||
		(rule.Type == "xor" || rule.Type == "text-xor") && len(rule.keyBytes) == 0 {
		local := *rule
		if err := prepareCoverDecrypt(&local); err != nil {
			return nil, false
		}
		rule = &local
	}
	switch rule.Type {
	case "aes-cbc":
		return nativeDecodeDeclaredAESCBC(data, rule)
	case "aes-ecb":
		return nativeDecodeDeclaredAESECB(data, rule)
	case "xor":
		return nativeDecodeDeclaredXOR(data, rule)
	case "text-xor":
		return nativeDecodeDeclaredTextXOR(data, rule)
	default:
		return nil, false
	}
}

func nativeDecodeDeclaredAESCBC(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	if decrypt.block == nil || len(decrypt.ivBytes) != aes.BlockSize {
		return nil, false
	}
	encrypted := data
	if bytes.HasPrefix(encrypted, []byte("Salted__")) && len(encrypted) > 16 {
		encrypted = encrypted[16:]
	}
	if len(encrypted) == 0 {
		return nil, false
	}
	if decrypt.Padding == "none" && len(encrypted)%aes.BlockSize != 0 {
		return nil, false
	}
	aligned := (len(encrypted) + aes.BlockSize - 1) / aes.BlockSize * aes.BlockSize
	var probeBuf [256]byte
	probeAligned := min(aligned, len(probeBuf))
	probeSrc := min(len(encrypted), probeAligned)
	copy(probeBuf[:probeSrc], encrypted[:probeSrc])
	cipher.NewCBCDecrypter(decrypt.block, decrypt.ivBytes).CryptBlocks(probeBuf[:probeAligned], probeBuf[:probeAligned])
	probeSlice := probeBuf[:probeSrc]
	if len(encrypted) <= len(probeBuf) {
		if decrypt.Padding != "none" {
			if unpadded, err := Pkcs7Unpad(probeSlice, aes.BlockSize); err == nil {
				probeSlice = unpadded
			}
		}
		if nativeIsCoverImage(probeSlice) {
			return append([]byte(nil), probeSlice...), true
		}
		return nil, false
	}
	if !nativeIsCoverImage(probeSlice) {
		return nil, false
	}
	plain := make([]byte, aligned)
	copy(plain[:probeAligned], probeBuf[:probeAligned])
	copy(plain[probeAligned:], encrypted[probeAligned:])
	cipher.NewCBCDecrypter(decrypt.block, encrypted[probeAligned-aes.BlockSize:probeAligned]).CryptBlocks(plain[probeAligned:], plain[probeAligned:])
	plain = plain[:len(encrypted)]
	if decrypt.Padding != "none" {
		if unpadded, err := Pkcs7Unpad(plain, aes.BlockSize); err == nil {
			plain = unpadded
		}
	}
	if !nativeIsCoverImage(plain) {
		return nil, false
	}
	return plain, true
}

func nativeDecodeDeclaredAESECB(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	if decrypt.block == nil || len(data) == 0 || len(data)%aes.BlockSize != 0 {
		return nil, false
	}
	var probeBuf [256]byte
	probeLen := min(len(probeBuf), len(data))
	for offset := 0; offset < probeLen; offset += aes.BlockSize {
		decrypt.block.Decrypt(probeBuf[offset:offset+aes.BlockSize], data[offset:offset+aes.BlockSize])
	}
	if len(data) == probeLen {
		probeSlice := probeBuf[:probeLen]
		if decrypt.Padding == "pkcs7" {
			if unpadded, err := Pkcs7Unpad(probeSlice, aes.BlockSize); err == nil {
				probeSlice = unpadded
			}
		}
		if nativeIsCoverImage(probeSlice) {
			return append([]byte(nil), probeSlice...), true
		}
		return nil, false
	}
	if !nativeIsCoverImage(probeBuf[:probeLen]) {
		return nil, false
	}
	plain := make([]byte, len(data))
	copy(plain[:probeLen], probeBuf[:probeLen])
	for offset := probeLen; offset < len(data); offset += aes.BlockSize {
		decrypt.block.Decrypt(plain[offset:offset+aes.BlockSize], data[offset:offset+aes.BlockSize])
	}
	if decrypt.Padding == "pkcs7" {
		if unpadded, err := Pkcs7Unpad(plain, aes.BlockSize); err == nil {
			plain = unpadded
		}
	}
	if !nativeIsCoverImage(plain) {
		return nil, false
	}
	return plain, true
}

func nativeDecodeDeclaredXOR(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	if image, ok := nativeDecodeXORWithKey(data, decrypt.keyBytes, decrypt.Limit); ok {
		return image, true
	}
	if len(decrypt.altKeyBytes) > 0 {
		return nativeDecodeXORWithKey(data, decrypt.altKeyBytes, decrypt.Limit)
	}
	return nil, false
}

func nativeDecodeXORWithKey(data, key []byte, limit int) ([]byte, bool) {
	if len(key) == 0 || len(data) == 0 {
		return nil, false
	}
	xorTotal := len(data)
	if limit > 0 {
		xorTotal = min(xorTotal, limit)
	}
	var probeBuf [256]byte
	probeLen := min(len(probeBuf), len(data))
	probeXOR := min(probeLen, xorTotal)
	for index := 0; index < probeXOR; index++ {
		probeBuf[index] = data[index] ^ key[index%len(key)]
	}
	if probeXOR < probeLen {
		copy(probeBuf[probeXOR:probeLen], data[probeXOR:probeLen])
	}
	if !nativeIsCoverImage(probeBuf[:probeLen]) {
		return nil, false
	}
	if len(data) == probeLen {
		return append([]byte(nil), probeBuf[:probeLen]...), true
	}
	plain := make([]byte, len(data))
	copy(plain[:probeLen], probeBuf[:probeLen])
	for index := probeLen; index < xorTotal; index++ {
		plain[index] = data[index] ^ key[index%len(key)]
	}
	tailStart := max(probeLen, xorTotal)
	if tailStart < len(data) {
		copy(plain[tailStart:], data[tailStart:])
	}
	return plain, true
}

func nativeDecodeDeclaredTextXOR(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	if image, ok := nativeDecodeTextXORWithMask(data, decrypt.keyBytes, decrypt.Limit); ok {
		return image, true
	}
	if len(decrypt.altKeyBytes) == 1 {
		return nativeDecodeTextXORWithMask(data, decrypt.altKeyBytes, decrypt.Limit)
	}
	return nil, false
}

func nativeDecodeTextXORWithMask(data, key []byte, limitValue int) ([]byte, bool) {
	if len(data) < 16 || len(key) != 1 {
		return nil, false
	}
	mask := key[0]
	for index, char := range []byte("data:") {
		if data[index]^mask != char {
			return nil, false
		}
	}
	limit := limitValue
	if limit <= 0 {
		limit = coverDecryptDefaultText
	}
	decoded := append([]byte(nil), data...)
	for index := 0; index < min(limit, len(decoded)); index++ {
		decoded[index] ^= mask
	}
	text := string(decoded)
	comma := strings.IndexByte(text, ',')
	if comma < 0 {
		return nil, false
	}
	header := strings.ToLower(text[:comma])
	if !strings.HasPrefix(header, "data:image/") || !strings.HasSuffix(header, ";base64") {
		return nil, false
	}
	payload := strings.Map(func(char rune) rune {
		switch char {
		case ' ', '\t', '\r', '\n':
			return -1
		}
		return char
	}, text[comma+1:])
	image, err := base64.StdEncoding.DecodeString(payload)
	if err != nil {
		image, err = base64.RawStdEncoding.DecodeString(payload)
	}
	if err != nil || !nativeIsCoverImage(image) {
		return nil, false
	}
	return image, true
}

func nativeDecodeSingleByteXORCover(data []byte) ([]byte, bool) {
	image, _, ok := nativeDecodeSingleByteXORCoverWithRule(data)
	return image, ok
}

func nativeDecodeSingleByteXORCoverWithRule(data []byte) ([]byte, byte, bool) {
	if len(data) <= 16 {
		return nil, 0, false
	}
	key := data[0]
	payload := data[1:]
	var header [256]byte
	probeLen := min(len(header), len(payload))
	for index := 0; index < probeLen; index++ {
		header[index] = payload[index] ^ key
	}
	if !nativeIsCoverImage(header[:probeLen]) {
		return nil, 0, false
	}
	plain := make([]byte, len(payload))
	copy(plain, header[:probeLen])
	for index := probeLen; index < len(payload); index++ {
		plain[index] = payload[index] ^ key
	}
	return plain, key, true
}

// nativeDecodeRepeatingXORProbe is the generic fallback for covers whose
// first N bytes are XOR-obfuscated with a repeating key but whose module
// declared no (or a broken) coverDecrypt rule — e.g. old API1 modules or
// a stale protocol cache. It derives candidate keys from known image
// header templates and only accepts a result whose decoded header parses
// as a real image structure, so random payloads are not mangled.
func nativeDecodeRepeatingXORProbe(data []byte) ([]byte, bool) {
	image, _, _, ok := nativeDecodeRepeatingXORProbeWithRule(data)
	return image, ok
}

func nativeDecodeRepeatingXORProbeWithRule(data []byte) ([]byte, []byte, int, bool) {
	if len(data) < 64 {
		return nil, nil, 0, false
	}
	type template struct {
		known map[int]byte
		kind  string
	}
	jfif := map[int]byte{0: 0xff, 1: 0xd8, 2: 0xff, 3: 0xe0, 4: 0x00, 5: 0x10,
		6: 'J', 7: 'F', 8: 'I', 9: 'F', 10: 0x00, 11: 0x01, 12: 0x01}
	jfif12 := map[int]byte{0: 0xff, 1: 0xd8, 2: 0xff, 3: 0xe0, 4: 0x00, 5: 0x10,
		6: 'J', 7: 'F', 8: 'I', 9: 'F', 10: 0x00, 11: 0x01, 12: 0x02}
	exif := map[int]byte{0: 0xff, 1: 0xd8, 2: 0xff, 3: 0xe1,
		6: 'E', 7: 'x', 8: 'i', 9: 'f', 10: 0x00, 11: 0x00}
	// EXIF 段长（4,5）不定，但 TIFF 头（12-15）固定：补上后
	// 13 字节文本密钥只剩 2 个未知字节，可小范围试出。
	// 黄直连岭整批模块封面多为 EXIF JPEG，此前探测全灭。
	exifII := map[int]byte{0: 0xff, 1: 0xd8, 2: 0xff, 3: 0xe1,
		6: 'E', 7: 'x', 8: 'i', 9: 'f', 10: 0x00, 11: 0x00,
		12: 'I', 13: 'I', 14: 0x2a, 15: 0x00}
	exifMM := map[int]byte{0: 0xff, 1: 0xd8, 2: 0xff, 3: 0xe1,
		6: 'E', 7: 'x', 8: 'i', 9: 'f', 10: 0x00, 11: 0x00,
		12: 'M', 13: 'M', 14: 0x00, 15: 0x2a}
	// IFD 偏移通常为 8（16-19），钉死后 13 字节密钥零未知，
	// 避免段长字节试错出半坏图。
	exifII8 := map[int]byte{0: 0xff, 1: 0xd8, 2: 0xff, 3: 0xe1,
		6: 'E', 7: 'x', 8: 'i', 9: 'f', 10: 0x00, 11: 0x00,
		12: 'I', 13: 'I', 14: 0x2a, 15: 0x00, 16: 0x08, 17: 0x00, 18: 0x00, 19: 0x00}
	exifMM8 := map[int]byte{0: 0xff, 1: 0xd8, 2: 0xff, 3: 0xe1,
		6: 'E', 7: 'x', 8: 'i', 9: 'f', 10: 0x00, 11: 0x00,
		12: 'M', 13: 'M', 14: 0x00, 15: 0x2a, 16: 0x00, 17: 0x00, 18: 0x00, 19: 0x08}
	png := map[int]byte{0: 0x89, 1: 'P', 2: 'N', 3: 'G', 4: '\r', 5: '\n', 6: 0x1a, 7: '\n',
		8: 0x00, 9: 0x00, 10: 0x00, 11: 0x0d, 12: 'I', 13: 'H', 14: 'D', 15: 'R'}
	gif := map[int]byte{0: 'G', 1: 'I', 2: 'F', 3: '8', 4: '9', 5: 'a'}
	webp := map[int]byte{0: 'R', 1: 'I', 2: 'F', 3: 'F', 8: 'W', 9: 'E', 10: 'B', 11: 'P'}
	templates := []template{
		{png, "png"}, {jfif, "jpeg"}, {jfif12, "jpeg"}, {exifII8, "jpeg"}, {exifMM8, "jpeg"}, {exifII, "jpeg"}, {exifMM, "jpeg"}, {exif, "jpeg"}, {webp, "webp"}, {gif, "gif"},
	}
	limits := []int{100, 128, 256, 512, 1024, 2048, 4096, 8192, len(data)}
	for _, tpl := range templates {
		for keyLen := 4; keyLen <= 32; keyLen++ {
			key := make([]byte, keyLen)
			known := make([]bool, keyLen)
			consistent := true
			for pos, want := range tpl.known {
				if pos >= len(data) {
					consistent = false
					break
				}
				derived := data[pos] ^ want
				if known[pos%keyLen] && key[pos%keyLen] != derived {
					consistent = false
					break
				}
				key[pos%keyLen] = derived
				known[pos%keyLen] = true
			}
			if !consistent {
				continue
			}
			var unknown []int
			for i := range known {
				if !known[i] {
					unknown = append(unknown, i)
				}
			}
			if len(unknown) > 2 {
				continue
			}
			// 未知字节试值范围：已推导密钥字节全为可打印 ASCII 时
			// 未知字节也按可打印试（文本密钥，95^2 可控）；
			// 非文本密钥只试 1 个未知字节，避免 256^2 重活。
			printableKey := true
			for i := range known {
				if known[i] && (key[i] < 0x20 || key[i] > 0x7e) {
					printableKey = false
					break
				}
			}
			var values []byte
			switch {
			case len(unknown) == 0:
				values = []byte{0}
			case printableKey:
				for v := 0x20; v <= 0x7e; v++ {
					values = append(values, byte(v))
				}
			case len(unknown) == 1:
				for v := 0; v < 256; v++ {
					values = append(values, byte(v))
				}
			default:
				continue
			}
			attempts := 1
			for range unknown {
				attempts *= len(values)
			}
			for attempt := 0; attempt < attempts; attempt++ {
				candidate := append([]byte(nil), key...)
				value := attempt
				for _, index := range unknown {
					candidate[index] = values[value%len(values)]
					value /= len(values)
				}
				for _, limit := range limits {
					if limit > len(data) {
						continue
					}
					// 先只解头部窗口验证，避免 brute 时反复拷贝整图。
					window := min(len(data), 4096)
					head := make([]byte, window)
					decryptEnd := min(limit, window)
					copy(head[decryptEnd:], data[decryptEnd:window])
					for i := 0; i < decryptEnd; i++ {
						head[i] = data[i] ^ candidate[i%keyLen]
					}
					if !validProbedCover(head, tpl.kind) {
						continue
					}
					decoded := make([]byte, len(data))
					copy(decoded, data)
					for i := 0; i < limit; i++ {
						decoded[i] = data[i] ^ candidate[i%keyLen]
					}
					// limit 猜错会把尾部也解坏：用文件尾标记区分
					// 真 limit 与过大的 limit，避免返回半坏的图。
					if !validProbedCoverTail(decoded, tpl.kind) {
						continue
					}
					return decoded, candidate, limit, true
				}
			}
		}
	}
	return nil, nil, 0, false
}

func validProbedCoverTail(data []byte, kind string) bool {
	switch kind {
	case "jpeg":
		// 部分上游封面 EOI 后带填充字节（黄直连岭实测 ffd9 后跟
		// 重复填充），尾标记在末尾小窗口内即算完整。
		if len(data) < 2 {
			return false
		}
		window := data[max(0, len(data)-256):]
		return bytes.Contains(window, []byte{0xff, 0xd9})
	case "png":
		iend := []byte{0x00, 0x00, 0x00, 0x00, 'I', 'E', 'N', 'D', 0xae, 0x42, 0x60, 0x82}
		if len(data) < len(iend) {
			return false
		}
		window := data[max(0, len(data)-256):]
		return bytes.Contains(window, iend)
	case "gif":
		if len(data) < 1 {
			return false
		}
		window := data[max(0, len(data)-256):]
		return bytes.IndexByte(window, 0x3b) >= 0
	case "webp":
		if len(data) < 8 {
			return false
		}
		size := int(data[4]) | int(data[5])<<8 | int(data[6])<<16 | int(data[7])<<24
		return size == len(data)-8
	}
	return false
}

func validProbedCover(data []byte, kind string) bool {
	switch kind {
	case "jpeg":
		return validJPEGHeader(data)
	case "png":
		if len(data) < 33 || !nativeIsCoverImage(data) {
			return false
		}
		width := int(data[16])<<24 | int(data[17])<<16 | int(data[18])<<8 | int(data[19])
		height := int(data[20])<<24 | int(data[21])<<16 | int(data[22])<<8 | int(data[23])
		if width <= 0 || height <= 0 || width > 20000 || height > 20000 {
			return false
		}
		crc := crc32.ChecksumIEEE(data[12:29])
		stored := uint32(data[29])<<24 | uint32(data[30])<<16 | uint32(data[31])<<8 | uint32(data[32])
		return crc == stored
	case "gif":
		if len(data) < 13 || !nativeIsCoverImage(data) {
			return false
		}
		width := int(data[6]) | int(data[7])<<8
		height := int(data[8]) | int(data[9])<<8
		return width > 0 && height > 0 && width <= 20000 && height <= 20000
	case "webp":
		if len(data) < 21 || !nativeIsCoverImage(data) {
			return false
		}
		chunk := string(data[12:16])
		return chunk == "VP8 " || chunk == "VP8L" || chunk == "VP8X"
	}
	return false
}

// validJPEGHeader walks JPEG markers until SOS/SOF, requiring sane
// segment lengths and a frame header with sane dimensions. A wrong XOR
// key or wrong decrypt limit corrupts segment lengths and fails here.
func validJPEGHeader(data []byte) bool {
	if len(data) < 4 || data[0] != 0xff || data[1] != 0xd8 {
		return false
	}
	offset := 2
	sawFrame := false
	for offset+4 <= len(data) && offset < 65536 {
		if data[offset] != 0xff {
			return false
		}
		marker := data[offset+1]
		if marker == 0xd9 {
			return sawFrame
		}
		if marker >= 0xd0 && marker <= 0xd7 || marker == 0x01 {
			offset += 2
			continue
		}
		length := int(data[offset+2])<<8 | int(data[offset+3])
		if length < 2 {
			return false
		}
		if offset+2+length > len(data) {
			// 头部窗口截断：已见到帧头即可，剩余段无法在此验证。
			return sawFrame
		}
		switch marker {
		case 0xe0:
			if length < 7 || string(data[offset+4:offset+9]) != "JFIF\x00" {
				return false
			}
		case 0xe1:
			if length < 8 || string(data[offset+4:offset+10]) != "Exif\x00\x00" {
				return false
			}
		case 0xc0, 0xc1, 0xc2:
			if length < 8 || data[offset+4] != 8 {
				return false
			}
			height := int(data[offset+5])<<8 | int(data[offset+6])
			width := int(data[offset+7])<<8 | int(data[offset+8])
			components := int(data[offset+9])
			if width <= 0 || height <= 0 || width > 20000 || height > 20000 ||
				components < 1 || components > 4 || length != 8+3*components {
				return false
			}
			sawFrame = true
		case 0xda: // SOS: entropy data follows, header parsed cleanly.
			if length < 6 || int(data[offset+4]) < 1 || int(data[offset+4]) > 4 ||
				length != 6+2*int(data[offset+4]) {
				return false
			}
			return sawFrame
		}
		offset += 2 + length
	}
	return sawFrame
}

func nativeIsCoverImage(data []byte) bool {
	if isHEICImage(data) {
		return true
	}
	if bytes.HasPrefix(data, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}) ||
		bytes.HasPrefix(data, []byte{0xff, 0xd8, 0xff}) || bytes.HasPrefix(data, []byte("GIF87a")) || bytes.HasPrefix(data, []byte("GIF89a")) {
		return true
	}
	if len(data) >= 12 && string(data[:4]) == "RIFF" && string(data[8:12]) == "WEBP" {
		return true
	}
	if len(data) >= 16 && string(data[4:8]) == "ftyp" {
		switch string(data[8:12]) {
		case "avif", "avis", "heic", "heix", "hevc", "hevx", "mif1":
			return true
		}
	}
	return false
}

func (cache *nativeCoverCache) collectPruneLocked(keep string) []string {
	if cache.size <= cache.limit && len(cache.entries) <= nativeCoverCacheEntries {
		return nil
	}
	targetBytes := cache.limit * 9 / 10
	targetEntries := nativeCoverCacheEntries * 9 / 10
	keys := make([]string, 0, len(cache.entries))
	for key := range cache.entries {
		if key != keep {
			keys = append(keys, key)
		}
	}
	sort.Slice(keys, func(i, j int) bool { return cache.entries[keys[i]].usedAt.Before(cache.entries[keys[j]].usedAt) })
	var evicted []string
	for _, key := range keys {
		if cache.size <= targetBytes && len(cache.entries) <= targetEntries {
			break
		}
		entry := cache.entries[key]
		cache.size -= entry.size
		delete(cache.entries, key)
		evicted = append(evicted, cache.coverPath(key, entry.heic))
	}
	return evicted
}

func (cache *nativeCoverCache) removeFiles(paths []string) {
	for _, filePath := range paths {
		_ = os.Remove(filePath)
	}
}

func (cache *nativeCoverCache) clearMemory() {
	cache.mu.Lock()
	defer cache.mu.Unlock()
	cache.memory = map[string]nativeMemoryCover{}
	cache.memorySize = 0
}

func (cache *nativeCoverCache) loadAddressMemory(ctx context.Context, drama LibraryDrama, force bool) ([]byte, error) {
	var hgxRules []CoverDecrypt
	var hgxReferer string
	if realURL, referer, rules, ok := parseHgxPicCover(drama.Cover); ok {
		drama.Cover, hgxReferer, hgxRules = realURL, referer, rules
	}
	drama.Cover = cache.downloader.repairCover(drama)
	address, err := url.Parse(drama.Cover)
	if err != nil || !ValidNativeCoverURL(address) {
		return nil, errors.New("海报地址无效")
	}
	source := canonicalProviderSource(drama.Source)
	if source == "" {
		source = SourceFromDramaID(drama.ID)
	}
	referer := nativeCoverReferer(cache.downloader, source, drama.Cover)
	if hgxReferer != "" {
		referer = hgxReferer
	}
	digest := sha256.Sum256([]byte(source + "\x00" + drama.Cover + "\x00" + referer))
	key := hex.EncodeToString(digest[:])
	cache.mu.Lock()
	if !force {
		if entry, found := cache.memory[key]; found {
			entry.usedAt = time.Now()
			cache.memory[key] = entry
			cache.mu.Unlock()
			return entry.data, nil
		}
	}
	call := cache.memoryPending[key]
	if call == nil {
		if len(cache.memoryPending) >= 256 {
			cache.mu.Unlock()
			return nil, errors.New("海报正在加载，请稍后重试")
		}
		call = &nativeMemoryCoverCall{done: make(chan struct{}), rules: hgxRules}
		cache.memoryPending[key] = call
		go cache.fetchMemory(key, source, drama, referer, call)
	}
	cache.mu.Unlock()
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-call.done:
		return call.data, call.err
	}
}

func (cache *nativeCoverCache) fetchMemory(key, source string, drama LibraryDrama, referer string, call *nativeMemoryCoverCall) {
	ctx, cancel := context.WithTimeout(withCoverDecryptRules(withProxySource(context.Background(), source), call.rules), 25*time.Second)
	defer cancel()
	var data []byte
	var err error
	select {
	case cache.slots <- struct{}{}:
		data, err = cache.download(ctx, source, drama.Cover, referer)
		<-cache.slots
	case <-ctx.Done():
		err = ctx.Err()
	}
	cache.mu.Lock()
	defer cache.mu.Unlock()
	if err == nil && int64(len(data)) <= nativeCoverMemoryBytes {
		cache.memorySize -= int64(len(cache.memory[key].data))
		cache.memory[key] = nativeMemoryCover{data: data, usedAt: time.Now()}
		cache.memorySize += int64(len(data))
		cache.pruneMemory(key)
	}
	call.data, call.err = data, err
	delete(cache.memoryPending, key)
	close(call.done)
}

func (cache *nativeCoverCache) pruneMemory(keep string) {
	if cache.memorySize <= nativeCoverMemoryBytes && len(cache.memory) <= nativeCoverMemoryEntries {
		return
	}
	targetBytes := int64(nativeCoverMemoryBytes) * 9 / 10
	targetEntries := nativeCoverMemoryEntries * 9 / 10
	keys := make([]string, 0, len(cache.memory))
	for key := range cache.memory {
		if key != keep {
			keys = append(keys, key)
		}
	}
	sort.Slice(keys, func(i, j int) bool { return cache.memory[keys[i]].usedAt.Before(cache.memory[keys[j]].usedAt) })
	for _, key := range keys {
		if cache.memorySize <= targetBytes && len(cache.memory) <= targetEntries {
			break
		}
		cache.memorySize -= int64(len(cache.memory[key].data))
		delete(cache.memory, key)
	}
}
