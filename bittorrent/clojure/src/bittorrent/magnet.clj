(ns bittorrent.magnet
  "A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url>"
  (:require [clojure.string :as str])
  (:import (java.net URLDecoder)
           (java.nio.charset StandardCharsets)
           (java.util HexFormat)))

(set! *warn-on-reflection* true)

(def ^:private hash-prefix "urn:btih:")

(defn- parameters
  "The link's key=value pairs, with the values URL-decoded. Pairs without an = are skipped."
  [^String query]
  (for [^String parameter (str/split query #"&")
        :let [equals (.indexOf parameter "=")]
        :when (>= equals 0)]
    [(subs parameter 0 equals)
     (URLDecoder/decode (subs parameter (inc equals)) StandardCharsets/UTF_8)]))

(defn parse
  "Returns {:info-hash bytes, :name string, :tracker-url string}."
  [^String link]
  (when-not (str/starts-with? link "magnet:?")
    (throw (IllegalArgumentException. (str "not a magnet link: " link))))
  (let [magnet (reduce (fn [magnet [k ^String v]]
                         (case k
                           "xt" (if (str/starts-with? v hash-prefix)
                                  (assoc magnet :info-hash (.parseHex (HexFormat/of) (subs v (count hash-prefix))))
                                  magnet)
                           "dn" (assoc magnet :name v)
                           "tr" (update magnet :tracker-url #(or % v)) ; we only use the first tracker
                           magnet))
                       {}
                       (parameters (subs link (count "magnet:?"))))]
    (when-not (:info-hash magnet)
      (throw (IllegalArgumentException. "magnet link has no xt=urn:btih: info hash")))
    magnet))
