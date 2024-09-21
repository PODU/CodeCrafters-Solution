(ns bittorrent.tracker
  "Asks an HTTP tracker which peers have the torrent."
  (:require [bittorrent.bencode :as bencode]
            [bittorrent.peer :as peer]
            [clojure.string :as str])
  (:import (java.io IOException)
           (java.net InetAddress InetSocketAddress URI)
           (java.net.http HttpClient HttpClient$Redirect HttpRequest HttpResponse HttpResponse$BodyHandlers)
           (java.nio.charset StandardCharsets)
           (java.time Duration)
           (java.util Arrays)))

(set! *warn-on-reflection* true)

(def ^:private unreserved
  (set (str "abcdefghijklmnopqrstuvwxyz" "ABCDEFGHIJKLMNOPQRSTUVWXYZ" "0123456789" "-_.~")))

(defn- percent-encode
  "URL-encodes raw bytes. The info hash is binary, so URLEncoder (which wants text) won't do."
  [^bytes data]
  (str/join (for [b data
                  :let [unsigned (bit-and (long b) 0xff)
                        c (char unsigned)]]
              (if (unreserved c) c (format "%%%02X" unsigned)))))

(defn- decode-compact-peers
  "Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port."
  [^bytes compact]
  (vec (for [i (range 0 (- (alength compact) 5) 6)]
         (let [address (InetAddress/getByAddress (Arrays/copyOfRange compact (int i) (int (+ i 4))))
               port (bit-or (bit-shift-left (bit-and (aget compact (+ i 4)) 0xff) 8)
                            (bit-and (aget compact (+ i 5)) 0xff))]
           (InetSocketAddress. address (int port))))))

(defn peers
  "Announces to the tracker and returns the peers it lists, as InetSocketAddresses."
  [^String tracker-url info-hash bytes-left]
  (let [query (str "info_hash=" (percent-encode info-hash)
                   "&peer_id=" peer/our-peer-id-text
                   "&port=6881&uploaded=0&downloaded=0"
                   "&left=" bytes-left
                   "&compact=1")
        uri (URI/create (str tracker-url (if (str/includes? (str tracker-url) "?") "&" "?") query))
        client (-> (HttpClient/newBuilder)
                   (.followRedirects HttpClient$Redirect/NORMAL)
                   (.connectTimeout (Duration/ofSeconds 10))
                   (.build))
        request (-> (HttpRequest/newBuilder uri)
                    (.timeout (Duration/ofSeconds 20))
                    (.GET)
                    (.build))
        response (.send client request (HttpResponse$BodyHandlers/ofByteArray))]
    (when (not= 200 (.statusCode response))
      (throw (IOException. (str "tracker answered with HTTP " (.statusCode response)))))
    (let [answer (bencode/decode (.body response))
          reason (get answer "failure reason")
          compact (get answer "peers")]
      (when (bytes? reason)
        (throw (IOException. (str "tracker refused: " (String. ^bytes reason StandardCharsets/UTF_8)))))
      (when-not (bytes? compact)
        (throw (IOException. "tracker didn't send a compact peer list")))
      (decode-compact-peers compact))))

(defn describe ^String [^InetSocketAddress peer]
  (str (.getHostAddress (.getAddress peer)) ":" (.getPort peer)))
