(ns http-server.request
  "Parses HTTP/1.x requests. A request is a map of :method, :target, :version,
  :headers and :body (a byte array). Header names are stored in lower case,
  since they're case-insensitive."
  (:refer-clojure :exclude [read read-line])
  (:require [clojure.string :as str])
  (:import (java.io ByteArrayOutputStream InputStream)
           (java.nio.charset StandardCharsets)
           (java.util Locale)))

(set! *warn-on-reflection* true)

(def ^:private max-line (* 8 1024))
(def ^:private max-headers 100)
(def ^:private max-body (* 16 1024 1024))

(defn- lower [^String s]
  (.toLowerCase s Locale/ROOT))

(defn- bad-request
  "Throws for a malformed request. status is the error to answer with, usually 400."
  [status message]
  (throw (ex-info message {::status status})))

(defn bad-request-status
  "The status to answer with, given an exception thrown by read."
  [e]
  (::status (ex-data e)))

(defn header [request name]
  (get-in request [:headers (lower name)]))

(defn path
  "The path part of the target, without any \"?query\"."
  [{:keys [target]}]
  (if-let [question (str/index-of target "?")]
    (subs target 0 question)
    target))

(defn keep-alive?
  "Should the connection stay open after this request? HTTP/1.1 keeps it
  open unless told \"close\", and HTTP/1.0 closes it unless told \"keep-alive\"."
  [request]
  (let [tokens (lower (or (header request "Connection") ""))]
    (if (= "HTTP/1.0" (:version request))
      (str/includes? tokens "keep-alive")
      (not (str/includes? tokens "close")))))

(defn- read-line
  "Reads one line, without its line ending. Lines should end in CRLF, but a bare
  LF is accepted too. Returns nil at the end of the stream if nothing was read."
  [^InputStream in]
  (let [line (ByteArrayOutputStream.)
        complete? (loop []
                    (let [b (.read in)]
                      (cond
                        (neg? b) (if (zero? (.size line))
                                   false
                                   (bad-request 400 "connection closed in the middle of a line"))
                        (== b (int \newline)) true
                        :else (do (.write line b)
                                  (when (> (.size line) max-line)
                                    (bad-request 431 "line too long"))
                                  (recur)))))]
    (when complete?
      (let [bytes (.toByteArray line)
            length (alength bytes)
            length (if (and (pos? length) (== (aget bytes (dec length)) (int \return)))
                     (dec length)
                     length)]
        (String. bytes 0 (int length) StandardCharsets/ISO_8859_1)))))

(defn- read-headers [in]
  (loop [headers {}]
    (let [line (read-line in)]
      (cond
        (nil? line) (bad-request 400 "connection closed in the middle of the headers")
        (= "" line) headers ; a blank line ends the headers
        (>= (count headers) max-headers) (bad-request 431 "too many headers")
        :else (let [colon (str/index-of line ":")]
                (when (or (nil? colon) (zero? colon))
                  (bad-request 400 (str "bad header line: " line)))
                (let [name (lower (str/trim (subs line 0 colon)))
                      value (str/trim (subs line (inc colon)))]
                  ;; A repeated header is the same as one header with the values joined by commas.
                  (recur (update headers name #(if % (str % ", " value) value)))))))))

(defn- read-chunked
  "Chunked bodies are a series of \"<size in hex>\\r\\n<data>\\r\\n\", ending with a chunk of size 0."
  [^InputStream in]
  (let [body (ByteArrayOutputStream.)]
    (loop []
      (let [size-line (or (read-line in)
                          (bad-request 400 "connection closed in the middle of a chunked body"))
            semicolon (str/index-of size-line ";") ; chunk extensions can follow the size; they're ignored
            hex (str/trim (if semicolon (subs size-line 0 semicolon) size-line))
            size (try
                   (Integer/parseInt hex 16)
                   (catch NumberFormatException _
                     (bad-request 400 (str "bad chunk size: " size-line))))]
        (when (or (neg? size) (> (+ (.size body) size) max-body))
          (bad-request 413 "body too big"))
        (if (zero? size)
          (do
            ;; Optional trailer headers follow the last chunk, up to a blank line.
            (loop []
              (let [trailer (read-line in)]
                (when (and trailer (not= "" trailer))
                  (recur))))
            (.toByteArray body))
          (let [chunk (.readNBytes in (int size))]
            (when (< (alength chunk) size)
              (bad-request 400 "connection closed in the middle of a chunk"))
            (.writeBytes body chunk)
            (read-line in) ; the CRLF after each chunk's data
            (recur)))))))

(defn- read-body [^InputStream in headers]
  (if-let [transfer-encoding (get headers "transfer-encoding")]
    (if (.equalsIgnoreCase "chunked" ^String transfer-encoding)
      (read-chunked in)
      (bad-request 501 (str "unsupported transfer encoding " transfer-encoding)))
    (if-let [content-length (get headers "content-length")]
      (let [length (try
                     (Long/parseLong content-length)
                     (catch NumberFormatException _
                       (bad-request 400 (str "bad Content-Length: " content-length))))]
        (when (neg? length)
          (bad-request 400 (str "bad Content-Length: " content-length)))
        (when (> length max-body)
          (bad-request 413 "body too big"))
        (let [body (.readNBytes in (int length))]
          (when (< (alength body) length)
            (bad-request 400 "connection closed before the whole body arrived"))
          body))
      (byte-array 0))))

(defn read
  "Reads the next request, or returns nil if the client closed the connection
  cleanly between requests. Throws an ex-info for a malformed request (see
  bad-request-status)."
  [in]
  ;; Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
  (when-let [request-line (loop [line (read-line in)]
                            (if (= "" line)
                              (recur (read-line in))
                              line))]
    (let [parts (str/split request-line #" ")
          [method target version] parts]
      (when (or (not= 3 (count parts)) (empty? method) (empty? target))
        (bad-request 400 (str "bad request line: " request-line)))
      (when-not (#{"HTTP/1.1" "HTTP/1.0"} version)
        (bad-request 505 (str "unsupported version " version)))
      (let [headers (read-headers in)]
        {:method method
         :target target
         :version version
         :headers headers
         :body (read-body in headers)}))))
