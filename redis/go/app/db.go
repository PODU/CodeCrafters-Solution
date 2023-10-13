package main

import (
	"sync"
	"time"
)

// database is the keyspace. Like real Redis, only one command runs at a time:
// callers hold mu. Blocking commands wait on changed, which is closed and
// replaced on every change so that they can check again.
type database struct {
	mu        sync.Mutex
	changed   chan struct{}
	values    map[string]any
	expiresAt map[string]int64

	// Bumped on every change to a key. WATCH remembers these, and EXEC compares.
	versions map[string]int64
}

func newDatabase() *database {
	return &database{
		changed:   make(chan struct{}),
		values:    map[string]any{},
		expiresAt: map[string]int64{},
		versions:  map[string]int64{},
	}
}

func nowMillis() int64 {
	return time.Now().UnixMilli()
}

// get returns nil for missing and expired keys.
func (db *database) get(key string) any {
	if deadline, ok := db.expiresAt[key]; ok && deadline <= nowMillis() {
		delete(db.values, key)
		delete(db.expiresAt, key)
	}
	return db.values[key]
}

// getAs is get, but complains if the key holds some other kind of value.
func getAs[T any](db *database, key string) (T, bool) {
	var zero T
	value := db.get(key)
	if value == nil {
		return zero, false
	}
	typed, ok := value.(T)
	if !ok {
		panic(errWrongType)
	}
	return typed, true
}

// put stores a value and leaves any expiry alone. SET clears it separately.
func (db *database) put(key string, value any) {
	db.values[key] = value
	db.touch(key)
}

// expireAt sets the deadline in Unix milliseconds; hasDeadline false clears it.
func (db *database) expireAt(key string, deadline int64, hasDeadline bool) {
	if hasDeadline {
		db.expiresAt[key] = deadline
	} else {
		delete(db.expiresAt, key)
	}
}

func (db *database) remove(key string) bool {
	existed := db.get(key) != nil
	delete(db.values, key)
	delete(db.expiresAt, key)
	if existed {
		db.touch(key)
	}
	return existed
}

// touch must be called after changing a value in place, like pushing onto a list.
func (db *database) touch(key string) {
	db.versions[key]++
	db.notifyAll()
}

func (db *database) version(key string) int64 {
	return db.versions[key]
}

func (db *database) notifyAll() {
	close(db.changed)
	db.changed = make(chan struct{})
}

// wait releases the lock until something changes or timeoutMillis passes
// (0 means no timeout), then takes it back. Callers loop and check again.
func (db *database) wait(timeoutMillis int64) {
	changed := db.changed
	db.mu.Unlock()
	defer db.mu.Lock()
	if timeoutMillis <= 0 {
		<-changed
		return
	}
	timer := time.NewTimer(time.Duration(timeoutMillis) * time.Millisecond)
	defer timer.Stop()
	select {
	case <-changed:
	case <-timer.C:
	}
}

func (db *database) keys() []string {
	var live []string
	for key := range db.values {
		if db.get(key) != nil {
			live = append(live, key)
		}
	}
	return live
}

func (db *database) typeOf(key string) string {
	switch db.get(key).(type) {
	case nil:
		return "none"
	case string:
		return "string"
	case *list:
		return "list"
	case *sortedSet:
		return "zset"
	case *stream:
		return "stream"
	default:
		return "unknown"
	}
}
