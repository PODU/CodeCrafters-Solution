(ns dns-server.forwarder
  "Passes questions on to another DNS server. That server only answers
  messages with a single question in them, so each question goes on its own."
  (:refer-clojure :exclude [resolve])
  (:require [dns-server.message :as message])
  (:import (clojure.lang ExceptionInfo)
           (java.net DatagramPacket DatagramSocket InetSocketAddress SocketTimeoutException)
           (java.util.concurrent ThreadLocalRandom)))

(set! *warn-on-reflection* true)

(def ^:private timeout-millis
  "Clients usually give up after about two seconds, so leave time to answer them anyway."
  1000)

(defn resolve
  "The upstream server's answers to one question, or nil if it never replied."
  [^InetSocketAddress upstream question recursion-desired?]
  ;; A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
  (let [id (.nextInt (ThreadLocalRandom/current) 0x10000)
        bytes (message/to-bytes
                {:header {:id id :response? false :opcode 0 :authoritative? false :truncated? false
                          :recursion-desired? recursion-desired? :recursion-available? false
                          :response-code 0}
                 :questions [question] :answers [] :authorities [] :additionals []})]
    ;; Each query gets its own socket, so replies can't get mixed up between threads.
    (with-open [socket (DatagramSocket.)]
      (.send socket (DatagramPacket. bytes (alength bytes) upstream))
      (let [buffer (byte-array 4096)
            deadline (+ (System/currentTimeMillis) timeout-millis)]
        (loop []
          (when (< (System/currentTimeMillis) deadline)
            ;; Stray packets don't get to stretch the wait past the deadline.
            (.setSoTimeout socket (int (max 1 (- deadline (System/currentTimeMillis)))))
            (let [packet (DatagramPacket. buffer (alength buffer))]
              (when (try
                      (.receive socket packet)
                      true
                      (catch SocketTimeoutException _
                        false))
                (let [reply (try
                              (message/parse (.getData packet) (.getLength packet))
                              (catch ExceptionInfo _
                                nil))] ; garbled: keep waiting
                  (if (and reply
                           (get-in reply [:header :response?])
                           (= id (get-in reply [:header :id])))
                    (:answers reply)
                    (recur)))))))))))
