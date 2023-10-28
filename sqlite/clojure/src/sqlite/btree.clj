(ns sqlite.btree
  "Walks the b-trees that hold tables and indexes.

  Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
  cells hold a child page plus the largest rowid in that child. Index entries
  live in interior cells as well as leaves, so a search has to look at both."
  (:require [sqlite.cursor :as cursor]
            [sqlite.page :as page]
            [sqlite.records :as records]
            [sqlite.values :as values]))

(set! *warn-on-reflection* true)

(defn- read-payload
  "Reads a cell's payload. A payload too big for its page keeps only its
  first part here. The rest goes in a chain of overflow pages, each of
  which starts with the number of the next one."
  ^bytes [db cell size table-leaf?]
  (let [usable (long (:usable-size db))
        size (long size)
        max-local (if table-leaf? (- usable 35) (- (quot (* (- usable 12) 64) 255) 23))]
    (if (<= size max-local)
      (cursor/take cell size)
      ;; How much stays on the page comes from this formula in the file format docs.
      (let [min-local (- (quot (* (- usable 12) 32) 255) 23)
            local (+ min-local (rem (- size min-local) (- usable 4)))
            local (if (> local max-local) min-local local)
            payload (byte-array size)
            data (:data cell)
            position (cursor/position cell)]
        (System/arraycopy data position payload 0 local)
        (loop [filled local
               overflow-page (cursor/u32 (cursor/cursor data (+ position local)))]
          (if (< filled size)
            (let [overflow (:data (page/fetch db overflow-page))
                  chunk (min (- size filled) (- usable 4))]
              (System/arraycopy overflow 4 payload filled chunk)
              (recur (+ filled chunk) (cursor/u32 (cursor/cursor overflow 0))))
            payload))))))

(defn scan-table
  "Every row of a table, in rowid order, as a lazy seq of [rowid payload]."
  [db root-page]
  (lazy-seq
    (let [page (page/fetch db root-page)
          cells (range (page/cell-count page))]
      (if (page/leaf? page)
        (map (fn [i]
               (let [cell (page/cell page i)
                     size (cursor/varint cell)
                     rowid (cursor/varint cell)]
                 [rowid (read-payload db cell size true)]))
             cells)
        (concat (mapcat #(scan-table db (cursor/u32 (page/cell page %))) cells)
                (scan-table db (page/right-most-pointer page)))))))

(defn count-rows
  "Counts rows without decoding any of them."
  [db root-page]
  (let [page (page/fetch db root-page)]
    (if (page/leaf? page)
      (page/cell-count page)
      (reduce + (count-rows db (page/right-most-pointer page))
              (map #(count-rows db (cursor/u32 (page/cell page %)))
                   (range (page/cell-count page)))))))

(defn find-row
  "Finds one row by rowid, or returns nil if there's no such row."
  [db root-page rowid]
  (let [rowid (long rowid)]
    (loop [page (page/fetch db root-page)]
      (if-not (page/leaf? page)
        ;; The row is under the first cell whose key is at least the rowid,
        ;; or under the right-most pointer if every key is smaller.
        (recur (page/fetch db (loop [low 0
                                     high (dec (page/cell-count page))
                                     child (page/right-most-pointer page)]
                                (if (> low high)
                                  child
                                  (let [middle (unsigned-bit-shift-right (+ low high) 1)
                                        cell (page/cell page middle)
                                        left-child (cursor/u32 cell)]
                                    (if (>= (cursor/varint cell) rowid)
                                      (recur low (dec middle) left-child)
                                      (recur (inc middle) high child)))))))
        (loop [low 0
               high (dec (page/cell-count page))]
          (when (<= low high)
            (let [middle (unsigned-bit-shift-right (+ low high) 1)
                  cell (page/cell page middle)
                  size (cursor/varint cell)
                  key (cursor/varint cell)]
              (cond
                (= key rowid) (read-payload db cell size true)
                (< key rowid) (recur (inc middle) high)
                :else (recur low (dec middle))))))))))

(defn search-index
  "The rowid of every index entry whose first column equals key, as a vector.
  Entries are sorted, so whole subtrees that are all too small or all too
  big get skipped without being read."
  [db root-page key]
  (letfn [(search [rowids page-number]
            (let [page (page/fetch db page-number)
                  leaf? (page/leaf? page)
                  cell-count (page/cell-count page)]
              (loop [i 0
                     rowids rowids]
                (if (= i cell-count)
                  (if leaf?
                    rowids
                    (search rowids (page/right-most-pointer page)))
                  (let [cell (page/cell page i)
                        left-child (when-not leaf? (cursor/u32 cell))
                        size (cursor/varint cell)
                        entry (records/decode (read-payload db cell size false) (:text-encoding db))
                        comparison (values/compare (first entry) key)]
                    (if (neg? comparison)
                      (recur (inc i) rowids) ; this entry, and everything to its left, is too small
                      (let [rowids (if leaf? rowids (search rowids left-child))]
                        (if (pos? comparison)
                          rowids ; everything from here on is too big
                          ;; the last column of an index entry is the rowid
                          (recur (inc i) (conj rowids (peek entry)))))))))))]
    (search [] root-page)))
