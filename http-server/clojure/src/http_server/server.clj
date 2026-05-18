(ns http-server.server
  "Accepts TCP connections and serves HTTP requests on them, one thread (a
  future) per connection."
  (:require [http-server.request :as request]
            [http-server.response :as response]
            [http-server.routes :as routes])
  (:import (clojure.lang ExceptionInfo)
           (java.io BufferedInputStream BufferedOutputStream IOException)
           (java.net InetSocketAddress ServerSocket Socket SocketTimeoutException)))

(set! *warn-on-reflection* true)

(def ^:private idle-timeout-millis
  "How long a kept-alive connection may sit idle before we close it."
  30000)

(defn- answer
  "Runs the handler, gzipping the response if the client wants that. An I/O
  error in the handler becomes a 500."
  [handler request]
  (try
    (let [response (handler request)]
      (if (and (response/has-body? response) (routes/accepts-gzip? request))
        (response/gzip response)
        response))
    (catch IOException e
      (binding [*out* *err*]
        (println (str "Error handling " (:method request) " " (:target request) ": " (.getMessage e))))
      (response/create 500))))

(defn- serve-next
  "Reads the next request on the connection and answers it. Returns true if the
  connection should stay open for another one."
  [handler in out]
  (if-let [request (try
                     (request/read in)
                     (catch ExceptionInfo e
                       (-> (response/create (request/bad-request-status e))
                           (response/header "Connection" "close")
                           (response/write-to out true))
                       nil))]
    (let [keep-alive (request/keep-alive? request)
          response (answer handler request)
          response (cond
                     (not keep-alive) (response/header response "Connection" "close")
                     ;; 1.0 clients need to be told it stays open
                     (= "HTTP/1.0" (:version request)) (response/header response "Connection" "keep-alive")
                     :else response)]
      (response/write-to response out (not= "HEAD" (:method request)))
      keep-alive)
    ;; The client hung up, or sent a bad request that has already been answered.
    false))

(defn- handle-connection [handler ^Socket socket]
  (with-open [socket socket]
    (try
      (.setSoTimeout socket idle-timeout-millis)
      (let [in (BufferedInputStream. (.getInputStream socket))
            out (BufferedOutputStream. (.getOutputStream socket))]
        (loop []
          (when (serve-next handler in out)
            (recur))))
      (catch SocketTimeoutException _
        nil)
      (catch IOException _
        ;; The client went away mid-request or mid-response. Nothing to tell them.
        nil))))

(defn serve
  "Listens on port forever, passing each request to handler, a function from a
  request map to a response map."
  [handler port]
  (with-open [server-socket (ServerSocket.)]
    ;; The tester restarts the program often. Without SO_REUSEADDR, binding
    ;; can fail while the previous run's sockets are still winding down.
    (.setReuseAddress server-socket true)
    (.bind server-socket (InetSocketAddress. (int port)))
    (println "Listening on port" port)
    (loop []
      (let [socket (.accept server-socket)]
        (future (handle-connection handler socket))
        (recur)))))
