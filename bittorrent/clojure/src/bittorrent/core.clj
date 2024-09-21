(ns bittorrent.core
  (:gen-class)
  (:require [bittorrent.bencode :as bencode]
            [bittorrent.downloader :as downloader]
            [bittorrent.magnet :as magnet]
            [bittorrent.peer :as peer]
            [bittorrent.torrent :as torrent]
            [bittorrent.tracker :as tracker]
            [clojure.string :as str])
  (:import (java.io Closeable IOException)
           (java.net InetSocketAddress)
           (java.nio.charset StandardCharsets)))

(set! *warn-on-reflection* true)

;; Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
(def ^:private unknown-length 999)

(defn- exit-with [message]
  (.println System/err (str message))
  (System/exit 1))

(defn- json-escape
  "The escapes Gson uses (with HTML escaping off), or nil to keep c as it is."
  [c]
  (let [code (int c)]
    (case c
      \" "\\\""
      \\ "\\\\"
      \tab "\\t"
      \backspace "\\b"
      \newline "\\n"
      \return "\\r"
      \formfeed "\\f"
      (when (or (< code 0x20) (== code 0x2028) (== code 0x2029))
        (format "\\u%04x" code)))))

(defn- json-string [^String text]
  (str "\"" (str/escape text json-escape) "\""))

(defn- to-json
  "Byte strings are shown as UTF-8 text. Keys were kept as Latin-1 to preserve
  their bytes, so they're turned back into those bytes and read as UTF-8 too."
  [value]
  (cond
    (bytes? value) (json-string (String. ^bytes value StandardCharsets/UTF_8))
    (map? value) (str "{"
                      (str/join "," (for [[^String k item] value]
                                      (str (json-string (String. (.getBytes k StandardCharsets/ISO_8859_1) StandardCharsets/UTF_8))
                                           ":" (to-json item))))
                      "}")
    (sequential? value) (str "[" (str/join "," (map to-json value)) "]")
    :else (str value)))

(defn- parse-peer ^InetSocketAddress [^String text]
  (let [colon (.lastIndexOf text ":")]
    (InetSocketAddress. (subs text 0 colon) (Integer/parseInt (subs text (inc colon))))))

(defn- tracker-peers [{:keys [tracker-url info-hash length]}]
  (tracker/peers tracker-url info-hash length))

(defn- first-willing-peer
  "Tries the magnet's peers one at a time, with extensions on, until f returns
  something truthy for one of them. Returns that."
  [{:keys [tracker-url info-hash]} failure-message f]
  (or (some (fn [p]
              (try
                (with-open [^Closeable connection (peer/open p info-hash true)]
                  (peer/exchange-extension-handshakes! connection)
                  (f connection))
                (catch IOException e
                  (.println System/err (str "Skipping peer " (tracker/describe p) ": " (.getMessage e)))
                  nil)))
            (tracker/peers tracker-url info-hash unknown-length))
      (throw (IOException. ^String failure-message))))

(defn- magnet-handshake [magnet]
  (first-willing-peer magnet "couldn't complete a handshake with any peer"
                      (fn [connection]
                        (println (str "Peer ID: " (torrent/hex (peer/remote-peer-id connection))))
                        (when-let [id (peer/metadata-extension-id connection)]
                          (println (str "Peer Metadata Extension ID: " id)))
                        true)))

(defn- magnet-torrent
  "Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time."
  [{:keys [tracker-url info-hash] :as magnet}]
  (first-willing-peer magnet "no peer would give us the torrent's metadata"
                      (fn [connection]
                        (torrent/from-info tracker-url (peer/fetch-metadata connection info-hash) info-hash))))

(defn- download-piece [torrent with-extensions? output index]
  (downloader/download-piece torrent (tracker-peers torrent) with-extensions? (Integer/parseInt index) output))

(defn- download-all [torrent with-extensions? output]
  (downloader/download-all torrent (tracker-peers torrent) with-extensions? output))

(defn- run [[command & args]]
  (let [arg #(nth args (dec %))] ; numbered like the command line: (arg 1) is the word after the command
    (case command
      "decode" (println (to-json (bencode/decode (.getBytes ^String (arg 1) StandardCharsets/UTF_8))))
      "info" (println (torrent/describe (torrent/from-file (arg 1))))
      "peers" (doseq [p (tracker-peers (torrent/from-file (arg 1)))]
                (println (tracker/describe p)))
      "handshake" (let [{:keys [info-hash]} (torrent/from-file (arg 1))]
                    (with-open [^Closeable connection (peer/open (parse-peer (arg 2)) info-hash false)]
                      (println (str "Peer ID: " (torrent/hex (peer/remote-peer-id connection))))))
      ;; download_piece -o <output> <torrent> <index>
      "download_piece" (download-piece (torrent/from-file (arg 3)) false (arg 2) (arg 4))
      ;; download -o <output> <torrent>
      "download" (download-all (torrent/from-file (arg 3)) false (arg 2))
      "magnet_parse" (let [{:keys [tracker-url info-hash]} (magnet/parse (arg 1))]
                       (println (str "Tracker URL: " tracker-url))
                       (println (str "Info Hash: " (torrent/hex info-hash))))
      "magnet_handshake" (magnet-handshake (magnet/parse (arg 1)))
      "magnet_info" (println (torrent/describe (magnet-torrent (magnet/parse (arg 1)))))
      "magnet_download_piece" (download-piece (magnet-torrent (magnet/parse (arg 3))) true (arg 2) (arg 4))
      "magnet_download" (download-all (magnet-torrent (magnet/parse (arg 3))) true (arg 2))
      (exit-with (str "Unknown command: " command)))))

(defn -main [& args]
  (when (< (count args) 2)
    (exit-with "Usage: ./your_program.sh <command> [args...]"))
  (try
    (run args)
    (catch IOException e
      (exit-with (str "Error: " (.getMessage e))))
    (catch IllegalArgumentException e
      (exit-with (str "Error: " (.getMessage e))))))
