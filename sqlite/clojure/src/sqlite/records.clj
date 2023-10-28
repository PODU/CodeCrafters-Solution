(ns sqlite.records
  "The record format, which is how SQLite stores a row: a header listing each
  column's \"serial type\", then the column values back to back.
  https://www.sqlite.org/fileformat.html#record_format

  Values come back as nil, Long, Double, String or byte[]."
  (:require [sqlite.cursor :as cursor])
  (:import (java.nio.charset Charset)))

(set! *warn-on-reflection* true)

(defn- read-value [body ^long serial-type ^Charset text-encoding]
  (case (min serial-type 12)
    0 nil
    1 (cursor/signed body 1)
    2 (cursor/signed body 2)
    3 (cursor/signed body 3)
    4 (cursor/signed body 4)
    5 (cursor/signed body 6)
    6 (cursor/signed body 8)
    7 (Double/longBitsToDouble (cursor/signed body 8))
    8 0 ; the constants 0 and 1 take no space in the body at all
    9 1
    (10 11) (throw (IllegalStateException. (str "reserved serial type " serial-type)))
    ;; From 12 up: even numbers are blobs, odd numbers are text.
    (if (even? serial-type)
      (cursor/take body (quot (- serial-type 12) 2))
      (String. (cursor/take body (quot (- serial-type 13) 2)) text-encoding))))

(defn decode
  "The values in a record, as a vector."
  [payload text-encoding]
  (let [header (cursor/cursor payload 0)
        header-size (cursor/varint header) ; this count includes the varint itself
        serial-types (loop [serial-types []]
                       (if (< (cursor/position header) header-size)
                         (recur (conj serial-types (cursor/varint header)))
                         serial-types))
        body (cursor/cursor payload header-size)]
    (mapv #(read-value body % text-encoding) serial-types)))
