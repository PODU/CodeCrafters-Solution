(ns bittorrent.torrent
  "What we need to know about a single-file torrent, whether it came from a
  .torrent file or a magnet link. A torrent is a map of :tracker-url,
  :info-hash, :length, :piece-length and :piece-hashes."
  (:require [bittorrent.bencode :as bencode]
            [clojure.java.io :as io]
            [clojure.string :as str])
  (:import (java.nio.charset StandardCharsets)
           (java.nio.file Files)
           (java.security MessageDigest)
           (java.util Arrays HexFormat)))

(set! *warn-on-reflection* true)

(defn sha1 ^bytes [^bytes data]
  (.digest (MessageDigest/getInstance "SHA-1") data))

(defn hex ^String [^bytes data]
  (.formatHex (HexFormat/of) data))

(defn from-info
  "Builds a torrent from an info dictionary. For magnet links, the dictionary
  arrives from a peer instead of a file."
  [tracker-url info info-hash]
  (let [^bytes pieces (get info "pieces")
        length (get info "length")]
    (when-not (integer? length)
      (throw (IllegalArgumentException. "only single-file torrents are supported")))
    {:tracker-url tracker-url
     :info-hash info-hash
     :length length
     :piece-length (get info "piece length")
     :piece-hashes (mapv #(Arrays/copyOfRange pieces (int %) (int (+ % 20)))
                         (range 0 (alength pieces) 20))}))

(defn from-file [path]
  (let [metainfo (bencode/decode (Files/readAllBytes (.toPath (io/file path))))
        announce (String. ^bytes (get metainfo "announce") StandardCharsets/UTF_8)
        info (get metainfo "info")]
    ;; The info hash is the SHA-1 of the info dictionary exactly as bencoded.
    (from-info announce info (sha1 (bencode/encode info)))))

(defn size-of-piece
  "Every piece is :piece-length long except the last, which gets whatever is left over."
  [{:keys [length piece-length]} index]
  (int (min piece-length (- length (* index piece-length)))))

(defn describe [{:keys [tracker-url length info-hash piece-length piece-hashes]}]
  (str/join "\n" (concat [(str "Tracker URL: " tracker-url)
                          (str "Length: " length)
                          (str "Info Hash: " (hex info-hash))
                          (str "Piece Length: " piece-length)
                          "Piece Hashes:"]
                         (map hex piece-hashes))))
