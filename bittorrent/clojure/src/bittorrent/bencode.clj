(ns bittorrent.bencode
  "Bencode, the format torrent files and trackers use. Decoded values are:
     strings      -> byte arrays (they're often binary, like piece hashes)
     integers     -> longs
     lists        -> vectors
     dictionaries -> sorted maps with string keys, decoded as Latin-1 so every byte survives

  Dictionaries are sorted maps, so re-encoding gives back the exact bytes. The
  info hash depends on that."
  (:import (java.io ByteArrayOutputStream)
           (java.nio.charset StandardCharsets)
           (java.util Arrays)))

(set! *warn-on-reflection* true)

(defn- fail [& parts]
  (throw (IllegalArgumentException. ^String (apply str parts))))

(defn- byte-at
  ^long [^bytes data ^long pos]
  (when (>= pos (alength data))
    (fail "unexpected end of bencoded data"))
  (long (aget data pos)))

(defn- read-until
  "Reads ASCII text from start up to terminator. Returns [text position-after-terminator]."
  [^bytes data ^long start terminator]
  (let [t (long (int terminator))]
    (loop [end start]
      (if (== (byte-at data end) t)
        [(String. data (int start) (int (- end start)) StandardCharsets/US_ASCII) (inc end)]
        (recur (inc end))))))

(declare decode-at)

(defn- decode-list [data ^long pos]
  (loop [pos pos
         items []]
    (if (== (byte-at data pos) (int \e))
      [items (inc pos)]
      (let [[item pos] (decode-at data pos)]
        (recur (long pos) (conj items item))))))

(defn- decode-dict [data ^long pos]
  (loop [pos pos
         entries (sorted-map)]
    (if (== (byte-at data pos) (int \e))
      [entries (inc pos)]
      (let [[k pos] (decode-at data pos)
            _ (when-not (bytes? k) (fail "dictionary key isn't a string at byte " pos))
            [v pos] (decode-at data pos)]
        (recur (long pos) (assoc entries (String. ^bytes k StandardCharsets/ISO_8859_1) v))))))

(defn- decode-at
  "Decodes the value starting at pos. Returns [value end-position]."
  [^bytes data ^long pos]
  (let [b (byte-at data pos)]
    (cond
      (== b (int \i)) (let [[^String text end] (read-until data (inc pos) \e)]
                        [(Long/parseLong text) end])
      (== b (int \l)) (decode-list data (inc pos))
      (== b (int \d)) (decode-dict data (inc pos))
      (<= (int \0) b (int \9))
      (let [[^String text start] (read-until data pos \:)
            start (long start)
            end (+ start (Integer/parseInt text))]
        (when (> end (alength data))
          (fail "string runs past the end of the data"))
        [(Arrays/copyOfRange data (int start) (int end)) end])
      :else (fail "unexpected byte '" (char (bit-and b 0xff)) "' at position " pos))))

(defn decode
  "Decodes data, which must hold exactly one bencoded value."
  [^bytes data]
  (let [[value end] (decode-at data 0)]
    (when (not= end (alength data))
      (fail "trailing data after bencoded value at byte " end))
    value))

(defn decode-prefix
  "Decodes one value from the start of data, and reports where it ended, as
  [value end-position]. Some messages have raw bytes after it."
  [^bytes data]
  (decode-at data 0))

(defn- ascii ^bytes [^String text]
  (.getBytes text StandardCharsets/US_ASCII))

(defn- write! [^ByteArrayOutputStream out value]
  (cond
    (bytes? value) (let [^bytes bs value]
                     (.writeBytes out (ascii (str (alength bs) ":")))
                     (.writeBytes out bs))
    (string? value) (write! out (.getBytes ^String value StandardCharsets/ISO_8859_1))
    (integer? value) (.writeBytes out (ascii (str "i" value "e")))
    (map? value) (do (.write out (int \d))
                     ;; Bencode wants keys in byte order. Sorted Latin-1 strings already are.
                     (doseq [[k item] (into (sorted-map) value)]
                       (write! out k)
                       (write! out item))
                     (.write out (int \e)))
    (sequential? value) (do (.write out (int \l))
                            (doseq [item value]
                              (write! out item))
                            (.write out (int \e)))
    :else (fail "can't bencode " (if (nil? value) "nil" (str "a " (.getSimpleName (class value)))))))

(defn encode
  "Bencodes value: byte arrays and strings, integers, maps with string keys, and sequences."
  ^bytes [value]
  (let [out (ByteArrayOutputStream.)]
    (write! out value)
    (.toByteArray out)))
