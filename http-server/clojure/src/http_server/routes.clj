(ns http-server.routes
  "The endpoints:
    GET  /                  200, empty
    GET  /echo/{text}       the text back, as text/plain
    GET  /user-agent        the User-Agent header back
    GET  /files/{name}      a file from the --directory
    POST /files/{name}      saves the body as a file in the --directory
  HEAD works wherever GET does."
  (:require [clojure.string :as str]
            [http-server.request :as request]
            [http-server.response :as response])
  (:import (java.nio.charset StandardCharsets)
           (java.nio.file Files InvalidPathException LinkOption NoSuchFileException OpenOption Path)
           (java.nio.file.attribute FileAttribute)
           (java.util Locale)))

(set! *warn-on-reflection* true)

(def ^:private ^LinkOption/1 follow-links (make-array LinkOption 0))

(defn- lower [^String s]
  (.toLowerCase s Locale/ROOT))

(defn- percent-decode
  "Turns %2F and friends back into characters. Returns nil if an escape is broken.
  Names without escapes go through the UTF-8 decode too, or a raw \"é\" would become \"Ã©\"."
  [^String text]
  (let [n (.length text)
        out (byte-array n)]
    (loop [i 0
           length 0]
      (if (>= i n)
        (String. out 0 (int length) StandardCharsets/UTF_8)
        (let [c (.charAt text i)]
          (if (= c \%)
            (when (< (+ i 2) n)
              (let [high (Character/digit (.charAt text (inc i)) 16)
                    low (Character/digit (.charAt text (+ i 2)) 16)]
                (when-not (or (neg? high) (neg? low))
                  (aset out length (unchecked-byte (bit-or (bit-shift-left high 4) low)))
                  (recur (+ i 3) (inc length)))))
            (do
              (aset out length (unchecked-byte (int c)))
              (recur (inc i) (inc length)))))))))

(defn- resolve-file
  "Maps a name from the URL to a file in the directory. Returns nil for
  names that would escape it, like \"../../etc/passwd\"."
  [^Path directory name]
  (let [decoded (percent-decode name)]
    (when-not (or (empty? decoded) (str/includes? decoded "\u0000"))
      (when-let [^Path file (try
                              (.normalize (.resolve directory ^String decoded))
                              (catch InvalidPathException _ nil))]
        (when (and (.startsWith file directory) (not= file directory))
          file)))))

(defn- read-file [directory name]
  (let [^Path file (resolve-file directory name)]
    (if (or (nil? file) (not (Files/isRegularFile file follow-links)))
      (response/create 404)
      (try
        (response/body (response/create 200) "application/octet-stream" (Files/readAllBytes file))
        (catch NoSuchFileException _deleted-just-now
          (response/create 404))))))

(defn- write-file [directory name ^bytes content]
  (let [^Path file (resolve-file directory name)]
    (if (or (nil? file) (Files/isDirectory file follow-links))
      (response/create 403)
      (do
        (Files/createDirectories (.getParent file) (make-array FileAttribute 0))
        (Files/write file content ^OpenOption/1 (make-array OpenOption 0))
        (response/create 201)))))

(defn- not-allowed [allowed]
  (response/header (response/create 405) "Allow" allowed))

(defn routes
  "Returns the handler: a function from a request to a response. directory is
  the --directory Path, or nil when it wasn't given."
  [^Path directory]
  (let [directory (when directory (.normalize (.toAbsolutePath directory)))]
    (fn handle [request]
      (let [path (request/path request)
            method (if (= "HEAD" (:method request)) "GET" (:method request))]
        (cond
          (= path "/")
          (if (= method "GET") (response/create 200) (not-allowed "GET, HEAD"))

          (str/starts-with? path "/echo/")
          (if (= method "GET") (response/text (subs path (count "/echo/"))) (not-allowed "GET, HEAD"))

          (= path "/user-agent")
          (if (= method "GET")
            (response/text (or (request/header request "User-Agent") ""))
            (not-allowed "GET, HEAD"))

          (and (str/starts-with? path "/files/") directory)
          (let [name (subs path (count "/files/"))]
            (case method
              "GET" (read-file directory name)
              "POST" (write-file directory name (:body request))
              (not-allowed "GET, HEAD, POST")))

          :else
          (response/create 404))))))

(defn accepts-gzip?
  "Picks gzip if the client's Accept-Encoding lists it, like \"deflate, gzip;q=0.8\".
  A q of 0 means \"not this one\"."
  [request]
  (if-let [accepted (request/header request "Accept-Encoding")]
    (if-let [parameters (some (fn [entry]
                                (let [[coding & parameters] (str/split entry #";")]
                                  (when (= "gzip" (some-> coding str/trim lower))
                                    (vec parameters))))
                              (str/split accepted #","))]
      (if-let [q (some (fn [parameter]
                         (let [parameter (lower (str/trim parameter))]
                           (when (str/starts-with? parameter "q=")
                             parameter)))
                       parameters)]
        (try
          (pos? (Double/parseDouble (subs q 2)))
          (catch NumberFormatException _
            false))
        true)
      false)
    false))
