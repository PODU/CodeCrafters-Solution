(ns http-server.response
  "An HTTP response is a map of :status, :headers (a vector of [name value]
  pairs, in the order they'll be written) and :body (a byte array). Build one
  up, then write it out in one go."
  (:import (java.io ByteArrayOutputStream OutputStream)
           (java.nio.charset StandardCharsets)
           (java.util.zip GZIPOutputStream)))

(set! *warn-on-reflection* true)

(def ^:private reasons
  {200 "OK"
   201 "Created"
   400 "Bad Request"
   403 "Forbidden"
   404 "Not Found"
   405 "Method Not Allowed"
   413 "Content Too Large"
   431 "Request Header Fields Too Large"
   500 "Internal Server Error"
   501 "Not Implemented"
   505 "HTTP Version Not Supported"})

(defn create [status]
  {:status status
   :headers []
   :body (byte-array 0)})

(defn header
  "Sets a header, replacing any earlier value for that name in place."
  [response name value]
  (update response :headers
          (fn [headers]
            (if (some #(= name (first %)) headers)
              (mapv #(if (= name (first %)) [name value] %) headers)
              (conj headers [name value])))))

(defn body [response content-type content]
  (-> response
      (header "Content-Type" content-type)
      (assoc :body content)))

(defn text
  "text comes from the request, which is read as ISO-8859-1 (one char per byte), so
  encoding it the same way sends back exactly the bytes the client sent."
  [^String text]
  (body (create 200) "text/plain" (.getBytes text StandardCharsets/ISO_8859_1)))

(defn gzip
  "Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size."
  [response]
  (let [compressed (ByteArrayOutputStream.)]
    (with-open [gzip (GZIPOutputStream. compressed)]
      (.write gzip ^bytes (:body response)))
    (-> response
        (assoc :body (.toByteArray compressed))
        (header "Content-Encoding" "gzip"))))

(defn has-body? [response]
  (pos? (alength ^bytes (:body response))))

(defn write-to
  "Writes the response to out. A response to HEAD gets the same headers as GET
  would, but no body."
  [{:keys [status headers ^bytes body]} ^OutputStream out include-body?]
  (let [head (str "HTTP/1.1 " status " " (get reasons status "Unknown") "\r\n"
                  (apply str (for [[name value] headers]
                               (str name ": " value "\r\n")))
                  ;; Content-Length is always sent, even when it's 0. Without it, a client on a
                  ;; kept-alive connection can't tell where this response ends and the next begins.
                  "Content-Length: " (alength body) "\r\n"
                  "\r\n")]
    (.write out (.getBytes head StandardCharsets/ISO_8859_1))
    (when include-body?
      (.write out body))
    (.flush out)))
