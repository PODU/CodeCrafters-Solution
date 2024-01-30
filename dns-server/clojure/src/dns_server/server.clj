(ns dns-server.server
  "Listens for DNS queries over UDP and answers each one on its own thread."
  (:require [dns-server.forwarder :as forwarder]
            [dns-server.message :as message])
  (:import (clojure.lang ExceptionInfo)
           (java.io IOException)
           (java.net DatagramPacket DatagramSocket SocketAddress)
           (java.util Arrays)
           (java.util.concurrent ExecutionException)))

(set! *warn-on-reflection* true)

(def ^:private placeholder-address
  "Handed out when there's no upstream server, or it had nothing for us."
  (byte-array [8 8 8 8]))
(def ^:private placeholder-ttl 60)
(def ^:private not-implemented 4)
(def ^:private format-error 1)

(defn- reply [id opcode recursion-desired? response-code questions answers]
  (message/to-bytes
    {:header {:id id :response? true :opcode opcode :authoritative? false :truncated? false
              :recursion-desired? recursion-desired? :recursion-available? false
              :response-code response-code}
     :questions questions :answers answers :authorities [] :additionals []}))

(defn- answers-for
  "upstream is nil when there's no server to forward to."
  [upstream {:keys [name type class] :as question} recursion-desired?]
  (or (when upstream
        (not-empty (forwarder/resolve upstream question recursion-desired?)))
      ;; Nobody to ask, or they didn't know: answer A questions with a fixed address.
      (if (and (= type message/type-a) (= class message/class-in))
        [{:name name :type message/type-a :class message/class-in
          :ttl placeholder-ttl :data placeholder-address}]
        [])))

(defn- resolved
  "Waits for a future from answers-for. Its failure means the whole reply fails."
  [pending]
  (try
    @pending
    (catch InterruptedException e
      (throw (IOException. "couldn't resolve a question" e)))
    (catch ExecutionException e
      (throw (IOException. "couldn't resolve a question" e)))))

(defn answer
  "Builds the reply to one request, or returns nil when it's too broken to reply to."
  [upstream ^bytes request]
  (if-let [query (try
                   (message/parse request (alength request))
                   (catch ExceptionInfo _
                     nil))]
    (let [{:keys [id response? opcode recursion-desired?]} (:header query)
          questions (:questions query)]
      (cond
        ;; Someone sent us a reply; answering it could start an endless back-and-forth.
        response? nil

        ;; Only standard queries (opcode 0) are supported.
        (not= 0 opcode)
        (reply id opcode recursion-desired? not-implemented questions [])

        :else
        ;; Ask about every question at once, so that several questions take no
        ;; longer than one. The answers still go out in question order.
        (let [pending (mapv #(future (answers-for upstream % recursion-desired?)) questions)]
          (reply id 0 recursion-desired? 0 questions (into [] (mapcat resolved) pending)))))
    ;; We can still say "format error", as long as there's an ID to reply to.
    (when (>= (alength request) 2)
      (let [id (bit-or (bit-shift-left (bit-and (aget request 0) 0xFF) 8)
                       (bit-and (aget request 1) 0xFF))]
        (reply id 0 false format-error [] [])))))

(defn- respond [upstream ^DatagramSocket socket request ^SocketAddress client]
  (try
    (when-let [^bytes reply (answer upstream request)]
      (.send socket (DatagramPacket. reply (alength reply) client)))
    (catch IOException e
      (binding [*out* *err*]
        (println (str "Couldn't answer " client ": " (.getMessage e)))))))

(defn serve
  "Answers queries on the UDP port forever, forwarding them to upstream (an
  InetSocketAddress) if it isn't nil."
  [upstream port]
  (with-open [socket (DatagramSocket. (int port))]
    (println "Listening on UDP port" port)
    (loop []
      (let [buffer (byte-array 4096)
            packet (DatagramPacket. buffer (alength buffer))]
        (.receive socket packet)
        (let [request (Arrays/copyOf (.getData packet) (.getLength packet))
              client (.getSocketAddress packet)]
          ;; Forwarding can take a while, so don't make other clients wait behind it.
          ;; A plain thread rather than a future, so that an unexpected exception
          ;; gets printed instead of disappearing into a future nobody derefs.
          (.start (Thread. ^Runnable #(respond upstream socket request client)))))
      (recur))))
