(ns sqlite.page
  "One b-tree page. The page header comes first, then an array of 2-byte
  pointers to the cells, which live at the far end of the page.
  Page 1 is special: the 100-byte file header sits in front of its page header.

  A page is a map of :number, :data and :header, the offset of the page header."
  (:require [sqlite.cursor :as cursor])
  (:import (java.io IOException)
           (java.nio ByteBuffer)
           (java.nio.channels FileChannel)
           (java.util Map)))

(set! *warn-on-reflection* true)

(def interior-index 0x02)
(def interior-table 0x05)
(def leaf-index 0x0A)
(def leaf-table 0x0D)

(defn fetch
  "Page number from the database, which is numbered from 1. Pages come out of
  the database's cache when they can."
  [{:keys [^FileChannel file ^Map cache page-size]} number]
  (or (.get cache number)
      (let [page-size (long page-size)
            buffer (ByteBuffer/allocate page-size)
            start (* (dec (long number)) page-size)]
        (while (.hasRemaining buffer)
          (when (neg? (.read file buffer (+ start (.position buffer))))
            (throw (IOException. (str "page " number " is past the end of the file")))))
        (let [page {:number number
                    :data (.array buffer)
                    :header (if (= 1 number) 100 0)}]
          (.put cache number page)
          page))))

(defn page-type ^long [{:keys [data header]}]
  (cursor/u8 (cursor/cursor data header)))

(defn leaf? [page]
  (let [type (page-type page)]
    (or (= type leaf-table) (= type leaf-index))))

(defn cell-count ^long [{:keys [data header]}]
  (cursor/u16 (cursor/cursor data (+ (long header) 3))))

(defn right-most-pointer
  "Interior pages point at one more child than they have cells: the right-most one."
  ^long [{:keys [data header]}]
  (cursor/u32 (cursor/cursor data (+ (long header) 8))))

(defn cell-offset
  "Where cell i starts, counted from the start of the page (even on page 1)."
  ^long [{:keys [data header] :as page} i]
  (let [header-size (if (leaf? page) 8 12)]
    (cursor/u16 (cursor/cursor data (+ (long header) header-size (* 2 (long i)))))))

(defn cell [{:keys [data] :as page} i]
  (cursor/cursor data (cell-offset page i)))
