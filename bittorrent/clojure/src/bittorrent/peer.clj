(ns bittorrent.peer
  "One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3)
  and the extension protocol (BEP 10)."
  (:require [bittorrent.bencode :as bencode]
            [bittorrent.torrent :as torrent])
  (:import (java.io BufferedInputStream BufferedOutputStream Closeable DataInputStream DataOutputStream IOException)
           (java.net InetSocketAddress Socket)
           (java.nio ByteBuffer)
           (java.nio.charset StandardCharsets)
           (java.security SecureRandom)
           (java.util Arrays)))

(set! *warn-on-reflection* true)

(defn- random-peer-id []
  (let [alphabet "abcdefghijklmnopqrstuvwxyz0123456789"
        random (SecureRandom.)]
    ;; A client tag first, as the common peer ID convention suggests.
    (apply str "-CJ0001-" (repeatedly 12 #(.charAt alphabet (.nextInt random (count alphabet)))))))

;; Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
(def our-peer-id-text (random-peer-id))
(def ^:private ^"[B" our-peer-id (.getBytes ^String our-peer-id-text StandardCharsets/US_ASCII))

(def ^:private ^"[B" protocol (.getBytes "BitTorrent protocol" StandardCharsets/US_ASCII))
(def ^:private block-size (* 16 1024))
(def ^:private max-pending-requests 5)

;; The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
(def ^:private our-metadata-extension-id 16)

(def ^:private msg-choke 0)
(def ^:private msg-unchoke 1)
(def ^:private msg-interested 2)
(def ^:private msg-bitfield 5)
(def ^:private msg-request 6)
(def ^:private msg-piece 7)
(def ^:private msg-extended 20)

;; state is an atom holding what we've learned about the peer so far.
(defrecord Connection [^Socket socket ^DataInputStream in ^DataOutputStream out state]
  Closeable
  (close [_] (.close socket)))

(defn- prefixed
  ^bytes [first-byte ^bytes payload]
  (let [result (byte-array (inc (alength payload)))]
    (aset-byte result 0 (unchecked-byte first-byte))
    (System/arraycopy payload 0 result 1 (alength payload))
    result))

(defn- send! [{:keys [^DataOutputStream out]} id ^bytes payload]
  (doto out
    (.writeInt (inc (alength payload)))
    (.writeByte (int id))
    (.write payload)
    (.flush)))

(defn- remember-extension-ids! [state ^bytes payload]
  (let [handshake (bencode/decode (Arrays/copyOfRange payload 1 (alength payload)))
        id (get-in handshake ["m" "ut_metadata"])]
    (when (integer? id)
      (swap! state assoc :metadata-extension-id (long id)))))

(defn- next-message!
  "Reads the next message as {:id :payload}, skipping keep-alives, and keeps
  track of the state messages (choke, unchoke, bitfield, extension handshake)
  along the way."
  [{:keys [^DataInputStream in state]}]
  (loop []
    (let [length (.readInt in)]
      (if (zero? length)
        (recur) ; keep-alive
        (let [id (.readUnsignedByte in)
              payload (byte-array (dec length))]
          (.readFully in payload) ; TCP may hand over a block in pieces, so read until we have it all
          (condp = id
            msg-choke (swap! state assoc :choked? true)
            msg-unchoke (swap! state assoc :choked? false)
            msg-bitfield (swap! state assoc :saw-bitfield? true)
            msg-extended (when (and (pos? (alength payload)) (zero? (aget payload 0)))
                           (remember-extension-ids! state payload))
            nil)
          {:id id :payload payload})))))

(defn- read-bytes ^bytes [^DataInputStream in n]
  (.readNBytes in (int n)))

(defn- handshake! [{:keys [^DataInputStream in ^DataOutputStream out state]} ^bytes info-hash with-extensions?]
  (let [reserved (byte-array 8)]
    (when with-extensions?
      (aset-byte reserved 5 0x10)) ; bit 20 from the right says "I support the extension protocol"
    (doto out
      (.writeByte (alength protocol))
      (.write protocol)
      (.write reserved)
      (.write info-hash)
      (.write our-peer-id)
      (.flush)))
  (let [protocol-length (.readUnsignedByte in)
        their-protocol (read-bytes in protocol-length)
        their-reserved (read-bytes in 8)
        their-info-hash (read-bytes in 20)
        their-peer-id (read-bytes in 20)]
    (when (or (not (Arrays/equals their-protocol protocol)) (not= 20 (alength their-peer-id)))
      (throw (IOException. "peer didn't answer with a BitTorrent handshake")))
    (when-not (Arrays/equals their-info-hash info-hash)
      (throw (IOException. "peer is serving a different torrent")))
    (swap! state assoc
           :remote-peer-id their-peer-id
           :remote-supports-extensions? (not (zero? (bit-and (aget their-reserved 5) 0x10))))))

(defn open
  "Connects and does the opening handshake. With extensions on, we also say we speak BEP 10."
  [^InetSocketAddress peer info-hash with-extensions?]
  (let [socket (Socket.)]
    (try
      (.connect socket peer (int 10000))
      (.setSoTimeout socket (int 30000)) ; a peer that goes quiet this long isn't coming back
      (let [connection (->Connection socket
                                     (DataInputStream. (BufferedInputStream. (.getInputStream socket)))
                                     (DataOutputStream. (BufferedOutputStream. (.getOutputStream socket)))
                                     (atom {:choked? true
                                            :sent-interested? false
                                            :saw-bitfield? false
                                            :remote-supports-extensions? false
                                            :metadata-extension-id nil
                                            :remote-peer-id nil}))]
        (handshake! connection info-hash with-extensions?)
        connection)
      (catch Throwable e
        (.close socket)
        (throw e)))))

(defn remote-peer-id ^bytes [connection]
  (:remote-peer-id @(:state connection)))

(defn metadata-extension-id
  "The peer's ID for ut_metadata, or nil if it doesn't support it."
  [connection]
  (:metadata-extension-id @(:state connection)))

(defn exchange-extension-handshakes!
  "Waits for the peer's bitfield, then trades extension handshakes if the peer
  supports them. Afterwards we know which ID it wants for ut_metadata."
  [{:keys [state] :as connection}]
  (while (not (:saw-bitfield? @state))
    (next-message! connection))
  (when (:remote-supports-extensions? @state)
    (send! connection msg-extended
           (prefixed 0 (bencode/encode {"m" {"ut_metadata" our-metadata-extension-id}})))
    (while (nil? (:metadata-extension-id @state))
      (next-message! connection))))

(defn fetch-metadata
  "Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash."
  [connection ^bytes info-hash]
  (let [their-id (metadata-extension-id connection)]
    (when-not their-id
      (throw (IOException. "peer doesn't support the metadata extension")))
    (send! connection msg-extended (prefixed their-id (bencode/encode {"msg_type" 0 "piece" 0})))
    (loop []
      (let [{:keys [id ^bytes payload]} (next-message! connection)]
        (if (or (not= id msg-extended)
                (zero? (alength payload))
                (not= (bit-and (aget payload 0) 0xff) our-metadata-extension-id))
          (recur)
          ;; The payload is a bencoded header, and the metadata itself follows straight after it.
          (let [body (Arrays/copyOfRange payload 1 (alength payload))
                [header header-end] (bencode/decode-prefix body)]
            (when (not= 1 (get header "msg_type"))
              (throw (IOException. "peer rejected our metadata request")))
            (let [metadata (Arrays/copyOfRange body (int header-end) (alength body))]
              (when-not (Arrays/equals (torrent/sha1 metadata) info-hash)
                (throw (IOException. "metadata from peer doesn't match the info hash")))
              (bencode/decode metadata))))))))

(defn- request-payload ^bytes [index begin length]
  (-> (ByteBuffer/allocate 12)
      (.putInt (int index))
      (.putInt (int begin))
      (.putInt (int length))
      (.array)))

(defn download-piece
  "Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash."
  ^bytes [{:keys [state] :as connection} index size ^bytes expected-hash]
  (when-not (:sent-interested? @state)
    (send! connection msg-interested (byte-array 0))
    (swap! state assoc :sent-interested? true))
  (while (:choked? @state)
    (next-message! connection))

  (let [size (long size)
        piece (byte-array size)
        block-count (quot (+ size (dec block-size)) block-size)]
    (loop [requested 0
           received 0]
      (when (< received block-count)
        ;; Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
        (let [requested (long (loop [requested requested]
                                (if (and (< requested block-count)
                                         (< (- requested received) max-pending-requests))
                                  (let [begin (* requested block-size)]
                                    (send! connection msg-request (request-payload index begin (min block-size (- size begin))))
                                    (recur (inc requested)))
                                  requested)))
              {:keys [id ^bytes payload]} (next-message! connection)]
          (cond
            (= id msg-choke) (throw (IOException. "peer choked us mid-piece"))
            (not= id msg-piece) (recur requested received)
            :else (let [buffer (ByteBuffer/wrap payload)
                        piece-index (.getInt buffer)
                        begin (.getInt buffer)]
                    (if (== piece-index (long index))
                      (do (.get buffer piece begin (.remaining buffer))
                          (recur requested (inc received)))
                      (recur requested received)))))))
    (when-not (Arrays/equals (torrent/sha1 piece) expected-hash)
      (throw (IOException. (str "piece " index " failed its hash check"))))
    piece))
