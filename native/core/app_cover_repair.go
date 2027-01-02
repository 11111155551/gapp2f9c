package core

import (
	"context"
	"encoding/base64"
	"errors"
	"io"
	"net/url"
	"os"
	"strings"
	"time"
)

type nativeCoverNetworkKey struct{}

type nativeCoverRepair struct {
	done    chan struct{}
	address string
	err     error
	retryAt time.Time
}

func (cache *nativeCoverCache) load(ctx context.Context, drama LibraryDrama, force bool) (string, string, error) {
	cache.mu.Lock()
	if repair := cache.repairs[drama.ID]; repair != nil && repair.address != "" {
		drama.Cover = repair.address
	}
	cache.mu.Unlock()
	path, key, err := cache.loadAddress(ctx, drama, force)
	if err == nil || ctx.Err() != nil {
		return path, key, err
	}
	address, repairErr := cache.repair(ctx, drama, force)
	if repairErr == nil && address != "" && address != drama.Cover {
		drama.Cover = address
		return cache.loadAddress(ctx, drama, force)
	}
	// 相对封面拼错域名兜底：同一路径换模块声明的其他域名重试。
	for _, candidate := range alternateCoverAddresses(drama) {
		drama.Cover = candidate
		if path, key, altErr := cache.loadAddress(ctx, drama, force); altErr == nil {
			cache.rememberRepairAddress(drama.ID, candidate)
			return path, key, nil
		}
		if ctx.Err() != nil {
			break
		}
	}
	return "", "", err
}

// alternateCoverAddresses builds same-path cover URLs on the module's
// other declared hosts. Relative covers (e.g. horizontalCover paths)
// resolved against the module baseUrl often land on the wrong host;
// the real cover host is usually in the manifest host list.
func alternateCoverAddresses(drama LibraryDrama) []string {
	source := canonicalProviderSource(drama.Source)
	if source == "" {
		source = SourceFromDramaID(drama.ID)
	}
	descriptor, ok := registeredDescriptor(source)
	if !ok || len(descriptor.StaticHosts) == 0 {
		return nil
	}
	parsed, err := url.Parse(drama.Cover)
	if err != nil || parsed.Path == "" || parsed.Path == "/" {
		return nil
	}
	var result []string
	for _, host := range descriptor.StaticHosts {
		host = strings.ToLower(strings.TrimSpace(host))
		if host == "" || strings.Contains(host, "*") || host == strings.ToLower(parsed.Hostname()) {
			continue
		}
		candidate := &url.URL{Scheme: "https", Host: host, Path: parsed.Path, RawQuery: parsed.RawQuery}
		result = append(result, candidate.String())
		if len(result) >= 8 {
			break
		}
	}
	return result
}

func (cache *nativeCoverCache) rememberRepairAddress(id, address string) {
	cache.mu.Lock()
	defer cache.mu.Unlock()
	if cache.repairs == nil {
		cache.repairs = map[string]*nativeCoverRepair{}
	}
	if entry := cache.repairs[id]; entry != nil {
		entry.address = address
		entry.err = nil
	} else {
		done := make(chan struct{})
		close(done)
		cache.repairs[id] = &nativeCoverRepair{done: done, address: address, retryAt: time.Now().Add(5 * time.Minute)}
	}
}

func (cache *nativeCoverCache) loadMemory(ctx context.Context, drama LibraryDrama, force bool) ([]byte, error) {
	cache.mu.Lock()
	if repair := cache.repairs[drama.ID]; repair != nil && repair.address != "" {
		drama.Cover = repair.address
	}
	cache.mu.Unlock()
	data, err := cache.loadAddressMemory(ctx, drama, force)
	if err == nil || ctx.Err() != nil {
		return data, err
	}
	address, repairErr := cache.repair(ctx, drama, force)
	if repairErr == nil && address != "" && address != drama.Cover {
		drama.Cover = address
		return cache.loadAddressMemory(ctx, drama, force)
	}
	for _, candidate := range alternateCoverAddresses(drama) {
		drama.Cover = candidate
		if data, altErr := cache.loadAddressMemory(ctx, drama, force); altErr == nil {
			cache.rememberRepairAddress(drama.ID, candidate)
			return data, nil
		}
		if ctx.Err() != nil {
			break
		}
	}
	return nil, err
}

func (cache *nativeCoverCache) repair(ctx context.Context, drama LibraryDrama, force bool) (string, error) {
	cache.mu.Lock()
	if previous := cache.repairs[drama.ID]; previous != nil {
		if previous.retryAt.IsZero() {
			cache.mu.Unlock()
			select {
			case <-ctx.Done():
				return "", ctx.Err()
			case <-previous.done:
				return previous.address, previous.err
			}
		}
		if !force && time.Now().Before(previous.retryAt) {
			cache.mu.Unlock()
			return previous.address, previous.err
		}
	}
	if len(cache.repairs) >= 512 {
		for id, entry := range cache.repairs {
			if !entry.retryAt.IsZero() {
				delete(cache.repairs, id)
				break
			}
		}
		if len(cache.repairs) >= 512 {
			cache.mu.Unlock()
			return "", errors.New("海报正在加载，请稍后重试")
		}
	}
	call := &nativeCoverRepair{done: make(chan struct{})}
	cache.repairs[drama.ID] = call
	cache.mu.Unlock()
	work, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	var address string
	var err error
	select {
	case cache.repairSlots <- struct{}{}:
		address, err = cache.downloader.nativeCoverAddress(work, drama)
		<-cache.repairSlots
	case <-work.Done():
		err = work.Err()
	}
	cache.mu.Lock()
	call.address, call.err, call.retryAt = address, err, time.Now().Add(5*time.Minute)
	close(call.done)
	cache.mu.Unlock()
	return address, err
}

func (engine *nativeEngine) loadCover(ctx context.Context, drama LibraryDrama, force bool) (map[string]any, error) {
	source := canonicalProviderSource(drama.Source)
	if source == "" {
		source = SourceFromDramaID(drama.ID)
	}
	if drama.Cover == "" {
		engine.mu.Lock()
		if cached, found := engine.lookupDramaLocked(source, drama.ID); found && cached.Cover != "" {
			drama.Cover = cached.Cover
		}
		engine.mu.Unlock()
	}
	if engine.downloader.isIncognito(source) {
		data, err := engine.covers.loadMemory(ctx, drama, force)
		if err != nil {
			return nil, err
		}
		if isHEICImage(data) {
			return map[string]any{"heic": true, "memory": true}, nil
		}
		return map[string]any{"bytes": base64.StdEncoding.EncodeToString(data), "heic": false}, nil
	}
	filePath, key, err := engine.covers.load(ctx, drama, force)
	if err != nil {
		return nil, err
	}
	engine.covers.mu.Lock()
	address := ""
	if entry := engine.covers.repairs[drama.ID]; entry != nil {
		address = entry.address
	}
	engine.covers.mu.Unlock()
	if address != "" && address != drama.Cover {
		engine.saveCoverAddress(drama.ID, address)
	}
	heic, err := engine.covers.isHEIC(key, filePath)
	if err != nil {
		return nil, err
	}
	return map[string]any{"path": filePath, "heic": heic}, nil
}

func (engine *nativeEngine) saveCoverAddress(id, address string) {
	source := nativeDramaSource(id)
	if engine.downloader.isIncognito(source) {
		return
	}
	engine.mu.Lock()
	changed := false
	for key, items := range engine.catalogs {
		if source != "" && nativeBaseSource(key) != source {
			continue
		}
		if idx, ok := engine.catalogIndexLocked(key)[id]; ok && idx < len(items) && items[idx].ID == id && items[idx].Cover != address {
			items[idx].Cover = address
			changed = true
		}
	}
	engine.mu.Unlock()
	if changed {
		engine.scheduleCatalogDiskWrite()
	}
}

func (engine *nativeEngine) prepareCover(ctx context.Context, drama LibraryDrama) (any, error) {
	source := canonicalProviderSource(drama.Source)
	if source == "" {
		source = SourceFromDramaID(drama.ID)
	}
	if engine.downloader.isIncognito(source) {
		data, err := engine.covers.loadMemory(ctx, drama, false)
		if err != nil {
			return nil, err
		}
		if !isHEICImage(data) {
			return map[string]any{"bytes": base64.StdEncoding.EncodeToString(data), "heic": false}, nil
		}
		image, err := extractHEICImage(data)
		if err != nil {
			return nil, err
		}
		output, err := os.CreateTemp("", ".decode-*.hevc")
		if err != nil {
			return nil, err
		}
		_, writeErr := output.Write(image.data)
		closeErr := output.Close()
		if writeErr != nil || closeErr != nil {
			os.Remove(output.Name())
			return nil, errors.Join(writeErr, closeErr)
		}
		return map[string]any{"heic": true, "memory": true, "input": output.Name(), "filters": strings.Join(image.filters, ",")}, nil
	}
	result, err := engine.loadCover(ctx, drama, false)
	if err != nil {
		return nil, err
	}
	if result["heic"] != true {
		return result, nil
	}
	file, err := os.Open(result["path"].(string))
	if err != nil {
		return nil, err
	}
	data, err := io.ReadAll(io.LimitReader(file, nativeCoverMaxBytes+1))
	file.Close()
	if err != nil {
		return nil, err
	}
	image, err := extractHEICImage(data)
	if err != nil {
		return nil, err
	}
	output, err := os.CreateTemp(engine.covers.directory, ".decode-*.hevc")
	if err != nil {
		return nil, err
	}
	_, writeErr := output.Write(image.data)
	closeErr := output.Close()
	if writeErr != nil || closeErr != nil {
		os.Remove(output.Name())
		return nil, errors.Join(writeErr, closeErr)
	}
	result["input"], result["filters"] = output.Name(), strings.Join(image.filters, ",")
	return result, nil
}
