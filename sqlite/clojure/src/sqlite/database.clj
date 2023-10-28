(ns sqlite.database
  "A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html"
  (:require [sqlite.btree :as btree]
            [sqlite.cursor :as cursor]
            [sqlite.records :as records])
  (:import (java.io Closeable File IOException)
           (java.nio ByteBuffer)
           (java.nio.channels FileChannel)
           (java.nio.charset StandardCharsets)
           (java.nio.file OpenOption StandardOpenOption)
           (java.util Arrays LinkedHashMap Map)))

(set! *warn-on-reflection* true)

(def ^:private ^"[B" magic (.getBytes "SQLite format 3\u0000" StandardCharsets/US_ASCII))

;; usable-size is the page size minus the bytes some extensions reserve at the
;; end of each page. cache holds pages by number, for sqlite.page/fetch.
(defrecord Database [page-size usable-size text-encoding ^FileChannel file ^Map cache]
  Closeable
  (close [_]
    (.close file)))

(defn- page-cache
  "Lookups by rowid keep coming back to the same few interior pages, so keep
  the most recently used pages around."
  ^Map []
  (proxy [LinkedHashMap] [64 (float 0.75) true]
    (removeEldestEntry [_eldest]
      (> (.size ^Map this) 256))))

(defn open ^java.io.Closeable [^String path]
  (let [file (FileChannel/open (.toPath (File. path)) (into-array OpenOption [StandardOpenOption/READ]))
        buffer (ByteBuffer/allocate 100)]
    (while (and (.hasRemaining buffer) (pos? (.read file buffer (long (.position buffer)))))
      ;; keep reading until the whole header is in
      )
    (let [header (.array buffer)]
      (when (or (.hasRemaining buffer)
                (not (Arrays/equals magic (Arrays/copyOf header (alength magic)))))
        (.close file)
        (throw (IOException. "file is not a database")))
      (let [size (cursor/u16 (cursor/cursor header 16))
            page-size (if (= size 1) 65536 size)] ; 65536 doesn't fit in two bytes, so it's stored as 1
        (->Database page-size
                    (- page-size (bit-and (aget header 20) 0xFF))
                    (case (cursor/u32 (cursor/cursor header 56))
                      2 StandardCharsets/UTF_16LE
                      3 StandardCharsets/UTF_16BE
                      StandardCharsets/UTF_8)
                    file
                    (page-cache))))))

(defn schema
  "sqlite_schema is an ordinary table whose b-tree is rooted at page 1. Each
  row is one table, index, view or trigger."
  [db]
  (mapv (fn [[_rowid payload]]
          (let [[entry-type entry-name table-name root-page sql] (records/decode payload (:text-encoding db))]
            {:type entry-type
             :name entry-name
             :table-name table-name
             :root-page (or root-page 0)
             :sql sql}))
        (btree/scan-table db 1)))
