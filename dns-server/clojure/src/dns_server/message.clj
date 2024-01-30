(ns dns-server.message
  "A DNS message: a 12-byte header, then the question, answer, authority and
  additional sections. The wire format is in RFC 1035, section 4.1.

  A message is a map of :header, :questions, :answers, :authorities and
  :additionals. The header holds only the flags; the section counts come from
  the vectors when the message is written. A question is a map of :name, :type
  and :class. A resource record adds :ttl and :data, which is kept as raw bytes:
  for an A record, the four bytes of the address."
  (:require [clojure.string :as str])
  (:import (java.io ByteArrayOutputStream)
           (java.nio.charset StandardCharsets)
           (java.util Arrays)))

(set! *warn-on-reflection* true)

(def type-a 1)
(def class-in 1)

(defn- malformed [message]
  (ex-info message {:type ::malformed}))

(defn- reader
  "Reads through the first length bytes of packet, keeping its place in :position."
  [packet length]
  {:packet packet :length length :position (volatile! 0)})

(defn- u8 [{:keys [^bytes packet length position]}]
  (let [p (long @position)]
    (when (>= p (long length))
      (throw (malformed "message ends early")))
    (vreset! position (inc p))
    (bit-and (aget packet p) 0xFF)))

(defn- u16 [reader]
  (bit-or (bit-shift-left (u8 reader) 8) (u8 reader)))

(defn- u32 [reader]
  (bit-or (bit-shift-left (u16 reader) 16) (u16 reader)))

(defn- read-name
  "A name is a run of labels, each a length byte and that many characters,
  ending with a zero length. To save space, a name can instead end with a
  pointer: two bytes starting with binary 11, whose other 14 bits give the
  offset of the rest of the name earlier in the message."
  [{:keys [^bytes packet length position]}]
  (let [length (long length)]
    (loop [cursor (long @position)
           labels []
           jumped false
           jumps 0]
      (when (>= cursor length)
        (throw (malformed "name runs past the end of the message")))
      (let [label-length (bit-and (aget packet cursor) 0xFF)]
        (cond
          (= 0xC0 (bit-and label-length 0xC0))
          (do
            (when (>= (inc cursor) length)
              (throw (malformed "name runs past the end of the message")))
            (when (> (inc jumps) 64)
              (throw (malformed "compression pointers go round in a loop")))
            (when-not jumped
              ;; reading carries on after the pointer, not after where it points
              (vreset! position (+ cursor 2)))
            (recur (bit-or (bit-shift-left (bit-and label-length 0x3F) 8)
                           (bit-and (aget packet (inc cursor)) 0xFF))
                   labels
                   true
                   (inc jumps)))

          (zero? label-length)
          (do
            (when-not jumped
              (vreset! position (inc cursor)))
            (str/join "." labels))

          :else
          (do
            (when (> (+ cursor 1 label-length) length)
              (throw (malformed "label runs past the end of the message")))
            (recur (+ cursor 1 label-length)
                   (conj labels (String. packet (int (inc cursor)) (int label-length) StandardCharsets/ISO_8859_1))
                   jumped
                   jumps)))))))

(defn- read-record [reader]
  (let [name (read-name reader)
        type (u16 reader)
        record-class (u16 reader)
        ttl (u32 reader)
        data-length (u16 reader)
        {:keys [^bytes packet length position]} reader
        start (long @position)]
    (when (> (+ start data-length) (long length))
      (throw (malformed "record data runs past the end of the message")))
    (vreset! position (+ start data-length))
    {:name name :type type :class record-class :ttl ttl
     :data (Arrays/copyOfRange packet (int start) (int (+ start data-length)))}))

(defn- read-records [reader count]
  (mapv (fn [_] (read-record reader)) (range count)))

(defn parse
  "Parses the first length bytes of packet. Throws an ExceptionInfo if they
  aren't a well-formed message."
  [packet length]
  (let [in (reader packet length)
        id (u16 in)
        flags (u16 in)
        header {:id id
                :response? (not (zero? (bit-and flags 0x8000)))
                :opcode (bit-and (bit-shift-right flags 11) 0xF)
                :authoritative? (not (zero? (bit-and flags 0x0400)))
                :truncated? (not (zero? (bit-and flags 0x0200)))
                :recursion-desired? (not (zero? (bit-and flags 0x0100)))
                :recursion-available? (not (zero? (bit-and flags 0x0080)))
                :response-code (bit-and flags 0xF)}
        question-count (u16 in)
        answer-count (u16 in)
        authority-count (u16 in)
        additional-count (u16 in)
        questions (mapv (fn [_]
                          (let [name (read-name in)
                                type (u16 in)
                                question-class (u16 in)]
                            {:name name :type type :class question-class}))
                        (range question-count))]
    {:header header
     :questions questions
     :answers (read-records in answer-count)
     :authorities (read-records in authority-count)
     :additionals (read-records in additional-count)}))

(defn- write-u16 [^ByteArrayOutputStream out value]
  (.write out (int (bit-and (bit-shift-right value 8) 0xFF)))
  (.write out (int (bit-and value 0xFF))))

(defn- write-name [^ByteArrayOutputStream out ^String name]
  (when-not (.isEmpty name)
    (doseq [^String label (str/split name #"\.")]
      (let [bytes (.getBytes label StandardCharsets/ISO_8859_1)]
        (when (or (zero? (alength bytes)) (> (alength bytes) 63))
          (throw (ex-info (str "bad label in " name) {:name name})))
        (.write out (alength bytes))
        (.writeBytes out bytes))))
  (.write out 0)) ; the root: an empty label ends every name

(defn- flag [set? bit]
  (if set? bit 0))

(defn to-bytes
  "Writes the message out without compressing names. The tester doesn't need
  it, and the answers stay small."
  ^bytes [{:keys [header questions answers authorities additionals]}]
  (let [out (ByteArrayOutputStream. 512)
        {:keys [id response? opcode authoritative? truncated?
                recursion-desired? recursion-available? response-code]} header]
    (write-u16 out id)
    (write-u16 out (bit-or (flag response? 0x8000)
                           (bit-shift-left (bit-and opcode 0xF) 11)
                           (flag authoritative? 0x0400)
                           (flag truncated? 0x0200)
                           (flag recursion-desired? 0x0100)
                           (flag recursion-available? 0x0080)
                           (bit-and response-code 0xF)))
    (write-u16 out (count questions))
    (write-u16 out (count answers))
    (write-u16 out (count authorities))
    (write-u16 out (count additionals))

    (doseq [{:keys [name type class]} questions]
      (write-name out name)
      (write-u16 out type)
      (write-u16 out class))
    (doseq [{:keys [name type class ttl ^bytes data]} (concat answers authorities additionals)]
      (write-name out name)
      (write-u16 out type)
      (write-u16 out class)
      (write-u16 out (unsigned-bit-shift-right ttl 16))
      (write-u16 out ttl)
      (write-u16 out (alength data))
      (.writeBytes out data))
    (.toByteArray out)))
